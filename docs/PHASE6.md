# Phase 6 — AWS deployment (ECS Fargate + ALB)

Phase 6 runs the same Docker image from Phases 0–5 on AWS: **CloudFormation**
creates a private network, a managed Postgres database, a container registry,
two Fargate tasks behind a load balancer, logs, and alarms. The app image itself
is unchanged — only where it runs is different.

> Status: implemented and verified. Deploy evidence lives in
> [`deploy/evidence/`](deploy/evidence/); teardown returns the account to its
> pre-Phase-6 state.

![Sentinel API - AWS architecture](images/aws-architecture.png)

*Diagram as code: [`scripts/architecture.py`](../scripts/architecture.py)
(`pip install diagrams` + Graphviz → `python scripts/architecture.py`).*

## Architecture

```
                        internet
                           │
                           ▼
                     ┌──────────┐  HTTP :80
                     │   ALB    │  public entry point
                     └────┬─────┘
              health check /ready every 30s
                          │
            ┌─────────────┴─────────────┐
            ▼                           ▼
      ┌───────────┐               ┌───────────┐
      │ Fargate   │               │ Fargate   │   2 tasks, 0.25 vCPU / 512 MB
      │ task 1    │               │ task 2    │   public subnets, public IPs
      └─────┬─────┘               └─────┬─────┘
            │        VPC 10.10.0.0/16   │
            └──────────┬────────────────┘
                       ▼  private subnets (no internet route)
                 ┌───────────┐
                 │ RDS       │  Postgres 16.14, db.t4g.micro, gp3
                 │ Postgres  │  SG allows 5432 only from the app SG
                 └───────────┘

  Secrets: 4 SSM SecureString params → injected into the task at start
  Logs:     task stdout → CloudWatch Logs (/aws/ecs/sentinel-api)
  Metrics:  Container Insights + ALB metrics → 5 CloudWatch alarms → SNS
  Images:   ECR (immutable tags, scan-on-push) ← docker push from your machine
```

### Why each piece exists

| Resource | Purpose | Local counterpart |
|---|---|---|
| VPC + 4 subnets | Isolated network; public for ALB/tasks, private for RDS | Docker networks (`frontend`/`backend`) |
| 3 security groups | ALB←internet:80, app←ALB:8000, db←app:5432 | `backend` internal network + no host port |
| ECR repository | Private image registry (immutable tags, scan-on-push) | Docker Desktop local image store |
| RDS Postgres | Managed DB: backups, patching, no host to maintain | `postgres:16` Compose service |
| Fargate service | Runs the containers; AWS manages the hosts | `docker compose up` on your machine |
| ALB + target group | Public entry, health-driven routing, rolling deploys | `ports: 8000:8000` + Compose `depends_on` |
| SSM SecureString | Encrypted secrets, injected at task start | `.env` file (gitignored) |
| CloudWatch Logs | JSON logs, 14-day retention | Promtail → Loki |
| Container Insights + alarms | CPU/memory/5xx/latency/unhealthy-host alerts | Prometheus → Alertmanager |

### Cost (us-east-1, while running)

| Item | Approx. |
|---|---|
| ALB | ~$16/mo |
| Fargate 2 × 0.25 vCPU / 0.5 GB | ~$18/mo |
| RDS db.t4g.micro (single-AZ, 20 GB gp3) | ~$12/mo |
| CloudWatch alarms/logs/SNS | ~$1/mo |
| **Total** | **~$47/mo** |

No NAT gateway (~$32/mo saved): Fargate tasks run in public subnets with
`AssignPublicIp: ENABLED`, while RDS stays in private subnets reachable only
from the app security group. Run `.\scripts\teardown.ps1` when you are done —
everything is gone in ~10 minutes.

## Layout

```
infra/
  sentinel-infra.yml   Stack A: VPC, subnets, security groups, ECR, RDS
  sentinel-app.yml     Stack B: log group, IAM roles, ECS, ALB, alarms
scripts/
  deploy.ps1           lint → secrets → Stack A → push image → Stack B → smoke → evidence
  teardown.ps1         empty ECR → Stack B → Stack A → delete secrets
docs/deploy/evidence/<timestamp>/   captured proof per deploy run
```

Stack A must exist before Stack B (B takes VPC/subnet/SG/ECR names as
parameters), which is why they are separate templates: you can rebuild the
compute layer without touching the database.

## Secrets design (SECURITY.md follow-up)

CloudFormation **cannot create SSM `SecureString` parameters** (only `String`),
so the deploy script owns the secrets:

1. First run generates three random alphanumeric secrets and creates them with
   `aws ssm put-parameter --type SecureString` (encrypted with the free
   AWS-managed KMS key):
   - `/sentinel/api/RDS_MASTER_PASSWORD`
   - `/sentinel/api/SECRET_KEY`
   - `/sentinel/api/DEMO_ADMIN_PASSWORD`
2. RDS reads its password back through a **dynamic reference**
   (`{{resolve:ssm-secure:/sentinel/api/RDS_MASTER_PASSWORD}}`) — the value
   never appears in the template or a change set.
3. After Stack A reports the RDS endpoint, the script composes
   `DATABASE_URL` and stores `/sentinel/api/DATABASE_URL`.
4. The task definition's `secrets:` section injects all four into the container
   at start; the **task execution role** is the only principal that can read
   them. Nothing secret lives in git, in the image, or in the task definition.

## Deploy

Prerequisites: Docker Desktop running, AWS CLI configured (default profile,
`us-east-1`), `cfn-lint` optional.

```powershell
.\scripts\deploy.ps1
# optional: -AlarmEmail you@example.com  (subscribe to alarm notifications)
#           -SkipBuild  (reuse the local image)
#           -SkipSmoke  (skip the HTTP smoke tests)
```

The script is idempotent: re-runs update the stacks, keep existing secrets, and
push the image under a new unique tag (ECR tags are immutable; a lifecycle
policy keeps the last 10 images).

First run: ~20 minutes (RDS provisioning dominates). Later runs: ~5 minutes.

On success it prints the ALB URL and writes evidence to
`docs/deploy/evidence/<timestamp>/`. Every run ends with 11 smoke tests:

| Test | Proves |
|---|---|
| `GET /ready`, `GET /health` | ALB → target routing + DB connectivity |
| `POST /auth/login`, `GET /auth/me` | JWT auth works with the SSM-injected password |
| items CRUD (create/list/get/update/delete) | full write path through RDS |
| `GET /metrics` | Prometheus exposition still works in the cloud |
| `GET /debug/error → 404` | `DEBUG=false` outside demos |

## Teardown

```powershell
.\scripts\teardown.ps1              # removes stacks, images, and secrets
.\scripts\teardown.ps1 -KeepSecrets # leave the SSM parameters in place
```

Order matters: ECR refuses to delete a non-empty repository, and the app stack
must die before the network/database stack.

## Monitoring on AWS (vs. the local stack)

Phases 2–5 run Prometheus/Grafana/Loki on Docker, where we control the host.
Fargate gives no Docker socket (Promtail's discovery trick dies) and task IPs
change on every restart (static Prometheus scraping breaks), so Phase 6 uses
the AWS-native equivalents instead of porting that stack:

| Local | AWS |
|---|---|
| Promtail → Loki | `awslogs` driver → CloudWatch Logs |
| Prometheus scrape | Container Insights + ALB metrics |
| Alertmanager | 5 CloudWatch alarms → SNS topic |
| Grafana dashboards | CloudWatch console |

Alarms (all in `infra/sentinel-app.yml`): `sentinel-unhealthy-hosts`
(cloud `SentinelApiDown`/`DatabaseNotReady`), `sentinel-target-5xx`,
`sentinel-latency-p95` (p95 > 500 ms), `sentinel-cpu-high` (>70%),
`sentinel-memory-high` (>80% — the pre-OOM warning INC-005 asked for).
The app still exports `/metrics`; scraping it with Prometheus in AWS is a
possible Phase 7.

## Deployment debugging notes (what actually broke)

Each failure below is a reusable lesson:

1. **`Requires capabilities: [CAPABILITY_NAMED_IAM]`** — CloudFormation needs
   `CAPABILITY_NAMED_IAM` (not `CAPABILITY_IAM`) when IAM resources set an
   explicit `RoleName`.
2. **Tasks failed with `AccessDenied ... ssm:GetParameters on resource:
   arn:aws:ssm:...:*`** — two mistakes stacked up: the parameter ARN in the
   policy had a double slash (`parameter//sentinel/...` — SSM ARNs put the
   parameter's leading `/` right after `parameter/`), and, once fixed,
   ARN-scoped `GetParameters` still denied. AWS's own ECS documentation uses
   `Resource: '*'` for this call, which is what finally worked. The CloudTrail
   event (`GetParameters`, `errorCode: AccessDenied`) showed the exact
   principal and settled the diagnosis.
3. **`ECS Deployment Circuit Breaker was triggered`** — the INC-002 safety net:
   two failed task starts → automatic stack rollback instead of a wedged
   service. The deploy script learned to delete `ROLLBACK_COMPLETE` stacks
   before retrying (they cannot be updated, only recreated).
4. **PowerShell 5.1 gotchas** — `--style` arguments need
   `ValueFromRemainingArguments` on function parameters; `.Count` is empty on a
   single `PSCustomObject` (wrap in `@(...)`); `describe-target-groups` takes
   `--load-balancer-arn` (singular) and no `--filters`.

## Evidence layout

Each `docs/deploy/evidence/<timestamp>/` contains:

| File | Shows |
|---|---|
| `summary.json` | URL, image URI, smoke-test results |
| `stack-infra.json`, `stack-app.json` | full CloudFormation stacks |
| `ecs-service.json` | desiredCount=2, circuit breaker, grace period |
| `ecs-cluster.json` | Container Insights enabled |
| `target-group.json` | health check on `/ready`, 30s/2/3 |
| `alarms.json` | the five CloudWatch alarms |
| `ecs-task-definition.json` | env vars + secret references (no values) |
| `ssm-parameter-names.txt` | secret parameter names (values never captured) |

Directories without `summary.json` are failed deploy attempts kept as part of
the debugging trail (their stack snapshots show the state when a run died); the
authoritative run is the one linked from the incident RCAs.

## Follow-ups closed by Phase 6

- INC-001: ALB target-group health check on `/ready` with probe-matching timing
- INC-002: ≥2 tasks behind the ALB + deployment circuit breaker with rollback
- INC-005: Container Insights memory metrics + `sentinel-memory-high` alarm;
  `DEBUG=false` verified (`/debug/*` returns 404)
- SECURITY.md: secrets live in SSM SecureString, not `.env`

## Possible Phase 7 items

- TLS: ACM certificate + HTTPS listener (needs a domain / Route 53 hosted zone)
- Subscribe the SNS alarm topic to email/SMS (`-AlarmEmail` already wires it)
- Multi-AZ RDS, automated backups, Secrets Manager rotation
- Prometheus scraping `/metrics` in AWS, or Grafana with CloudWatch/Loki plugins
- Synthetic canary on `/ready` (INC-002), WAF in front of the ALB
