# Sentinel API

A small, security-first FastAPI service built as a hands-on cloud/devops portfolio
project. It is designed to be **observed, secured, deliberately broken, and fixed** 
with metrics, logs, alerts, and incident reports as evidence.

> Status: Phase 0 (scaffold), Phase 1 (security baseline), Phase 2 (monitoring),
> Phase 3 (structured logging), Phase 4 (operator CLI), Phase 5 (incident
> response / RCA), and Phase 6 (AWS deployment: ECS Fargate + ALB behind
> CloudFormation) are implemented. See [`docs/SECURITY.md`](docs/SECURITY.md)
> for scan evidence, [`docs/incidents/`](docs/incidents/) for break/fix reports,
> and [`docs/PHASE6.md`](docs/PHASE6.md) for the cloud architecture and runbook.

## Stack

- FastAPI + SQLAlchemy 2.x
- PostgreSQL 16
- JWT auth (PyJWT) + bcrypt password hashing
- Docker Compose
- Prometheus + Grafana + Alertmanager + Loki + Promtail (optional `observability` profile)
- `sentinel` operator CLI (host-side Python + `requests`)
- Repeatable incident harness (`scripts/incidents/run-incident.ps1`)

## Architecture (local)

```
curl -> FastAPI (app) -> PostgreSQL (db)
              |
      +-------+--------+
      |                |
  /metrics          JSON logs
      |                |
  Prometheus       Promtail
      |                |
  Alertmanager       Loki
      |                |
      +----> Grafana <--+
```

The observability stack is opt-in via the `observability` Compose profile. It runs
Prometheus, Alertmanager, Grafana, Loki, and Promtail. The `sentinel` CLI talks to
the API, Prometheus, and Loki over HTTP. Phase 5 adds scripted incidents and RCAs;
Phase 6 deploys the same image to AWS (ECS Fargate behind an ALB, CloudFormation,
CloudWatch). cAdvisor remains a possible local enhancement for container-level
memory metrics.

## Quickstart

```powershell
copy .env.example .env
docker compose up -d --build
```

- App: http://localhost:8000
- OpenAPI docs: http://localhost:8000/docs
- Metrics: http://localhost:8000/metrics
- Postgres: **not exposed to the host**. Reach it with
  `docker compose exec db psql -U sentinel -d sentinel`.

Start the optional observability stack with
`docker compose --profile observability up -d` (see [Monitoring](#monitoring-phase-2)
and [Logging](#logging-phase-3)).

The database lives only on an internal Docker network; the app reaches it at
`db:5432`. This removes a host-exposed attack surface introduced in Phase 0.

## Security baseline (Phase 1)

Hardening applied to the image and Compose stack:

- Multi-stage `python:3.12-slim-trixie` build; deps live in `/opt/deps`, so the
  runtime has no venv, `pip`, or `setuptools`.
- Non-root `appuser` (UID/GID 10001) with a read-only root filesystem.
- `cap_drop: ALL`, `no-new-privileges:true`, memory and PID limits.
- DB not published to the host; internal-only `backend` network.
- Pinned direct dependencies; container `HEALTHCHECK`; log rotation.

Reproduce the before/after evidence (run `before` **prior** to rebuilding):

```powershell
.\scripts\scan.ps1 before
docker compose build --no-cache
.\scripts\scan.ps1 after
```

Scanners: Trivy, Gitleaks, pip-audit, Bandit. Raw output is written to
`docs/security/`, summarized in [`docs/SECURITY.md`](docs/SECURITY.md).

Install the local pre-commit hooks (optional, needs `pre-commit`):

```powershell
pip install pre-commit
pre-commit install
pre-commit run --all-files
```

## Monitoring (Phase 2)

The app exports Prometheus metrics at `/metrics` (excluded from OpenAPI):

- `http_requests_total{method,path,status}` — request counter
- `http_request_duration_seconds{method,path}` — latency histogram
- `sentinel_db_up` — `1`/`0` from the readiness check
- `sentinel_app_info{version,environment}` — build info

Start the observability stack:

```powershell
docker compose --profile observability up -d
```

| Service | URL | Notes |
|---|---|---|
| Prometheus | http://localhost:9090 | Targets, rules, alerts |
| Alertmanager | http://localhost:9093 | Alert routing UI |
| Grafana | http://localhost:3001 | `admin` / `admin` (dev only) |
| Loki | http://localhost:3100 | Log store (24h retention) |
| Promtail | internal `:9080` | Ships Docker logs to Loki |

The **Sentinel API** and **Sentinel Logs** dashboards are provisioned
automatically. The default profile (`docker compose up -d`) still runs only
`app` + `db`.

Alerts live in `observability/prometheus/alerts.yml`:

- `SentinelApiDown` — `up == 0` for 1m (critical)
- `SentinelApiRestarted` — `changes(process_start_time_seconds[2m]) > 0` for 30s
  (warning; catches quick OOM/crash restarts)
- `HighErrorRate` — 5xx share > 5% for 1m (warning; excludes
  `/health`, `/ready`, `/metrics`)
- `HighLatencyP95` — p95 > 500ms for 2m (warning; excludes
  `/health`, `/ready`, `/metrics`)
- `DatabaseNotReady` — `sentinel_db_up == 0` for 30s (critical)

The app seeds zero-valued counter and histogram series for known routes/statuses
at startup, so a burst immediately after a restart is visible to `rate()`.

Trigger and observe them manually:

```powershell
# HighErrorRate: burst of 500s
1..50 | ForEach-Object { curl.exe -s -o NUL http://localhost:8000/debug/error }

# HighLatencyP95: repeated 1s requests
1..30 | ForEach-Object { curl.exe -s -o NUL "http://localhost:8000/debug/latency?ms=1000" }

# SentinelApiDown: stop the app for >1m, then recover
docker compose stop app
Start-Sleep -Seconds 75
docker compose start app

# DatabaseNotReady: readiness records DB_UP=0 for 30s
docker compose stop db
Start-Sleep -Seconds 45
curl.exe -i http://localhost:8000/ready
docker compose start db

# OOM: exceed the 512 MiB limit + 512 MiB swap (automatic restart)
curl.exe -s -o NUL "http://localhost:8000/debug/memory?mb=1200&fill=true&hold_seconds=5"
```

For repeatable runs with evidence capture, use the incident harness described in
[Incident response](#incident-response-phase-5).

## Logging (Phase 3)

The app emits one JSON object per line. Every request gets an `X-Request-ID`
(accepted from the caller or generated), and access logs include `method`, `path`,
`status`, `duration_ms`, `client_ip`, and `request_id`. 5xx responses log at
`ERROR`, 4xx at `WARNING`, and everything else at `INFO`.

Promtail discovers only the `sentinel-api-app-1` container, parses the JSON, and
ships logs to Loki. Open the **Sentinel Logs** dashboard:

http://localhost:3001/d/sentinel-logs/sentinel-logs

Query Loki directly (URL-encoded LogQL):

```powershell
# Recent app logs
curl.exe -s "http://localhost:3100/loki/api/v1/query_range?query=%7Bservice%3D%22sentinel-api%22%7D&limit=5&direction=backward"

# Trace one request by ID
curl.exe -s "http://localhost:3100/loki/api/v1/query_range?query=%7Bservice%3D%22sentinel-api%22%7D%20%7C%3D%20%22demo-error-1%22&limit=5&direction=backward"
```

Generate a traceable error:

```powershell
curl.exe -s -H "X-Request-ID: demo-error-1" -o NUL http://localhost:8000/debug/error
```

Then search the **Sentinel Logs** dashboard for `demo-error-1`. Loki keeps 24h of
logs on the `loki-data` volume; Promtail positions live on `promtail-data`.

## CLI (Phase 4)

`sentinel` is a host-side operator CLI for the API and observability stack. It does
not change the app image; it only needs Python and `requests`.

```powershell
python -m pip install -r requirements-cli.txt
```

The wrapper simply calls `python sentinel.py`, so `python sentinel.py ...` works too.

Core commands:

```powershell
.\sentinel.cmd health
.\sentinel.cmd ready
.\sentinel.cmd wait
.\sentinel.cmd version
```

Items:

```powershell
.\sentinel.cmd items list
.\sentinel.cmd items create --name demo --description "created by CLI"
.\sentinel.cmd items get 1
.\sentinel.cmd items update 1 --description "updated by CLI"
.\sentinel.cmd items delete 1
```

Auth (the password prompt is hidden; `$token` captures the JWT):

```powershell
$token = .\sentinel.cmd auth login --username admin
.\sentinel.cmd auth me --token $token
```

Fault injection and observability:

```powershell
.\sentinel.cmd debug error
.\sentinel.cmd debug latency --ms 1000
.\sentinel.cmd debug db-fail
.\sentinel.cmd metrics --filter http_requests_total
.\sentinel.cmd alerts
.\sentinel.cmd logs --since 15m --limit 10
```

`logs` truncates long lines; pass `--json` for the raw Loki response. Common options
can go before or after the subcommand:

```powershell
.\sentinel.cmd --api-url http://localhost:8000 --json items list
.\sentinel.cmd items list --json
```

Environment variables: `SENTINEL_API_URL`, `SENTINEL_PROMETHEUS_URL`,
`SENTINEL_LOKI_URL`, `SENTINEL_USERNAME`, `SENTINEL_TOKEN`.

## Incident response (Phase 5)

The incidents are scripted so detection, diagnosis, recovery, and evidence capture
are repeatable. The harness checks the stack, captures a baseline, injects a fault,
waits for the expected alert, snapshots Prometheus/Loki/Docker state, restores the
service, and writes a timeline plus summary.

```powershell
.\scripts\incidents\run-incident.ps1 -Scenario db-outage
.\scripts\incidents\run-incident.ps1 -Scenario app-down
.\scripts\incidents\run-incident.ps1 -Scenario error-spike
.\scripts\incidents\run-incident.ps1 -Scenario latency-spike
.\scripts\incidents\run-incident.ps1 -Scenario memory-pressure
```

| Incident | Fault | Detection |
|---|---|---|
| [INC-001](docs/incidents/INC-001-database-outage.md) | stop `db` | `DatabaseNotReady`, `/ready` 503 |
| [INC-002](docs/incidents/INC-002-application-down.md) | stop `app` | `SentinelApiDown` |
| [INC-003](docs/incidents/INC-003-error-rate-spike.md) | 50x `/debug/error` | `HighErrorRate`, Loki `ERROR` |
| [INC-004](docs/incidents/INC-004-latency-spike.md) | 30x 1s `/debug/latency` | `HighLatencyP95` |
| [INC-005](docs/incidents/INC-005-memory-pressure-oom.md) | 1.2GB `/debug/memory` | Docker OOM/exit 137, `SentinelApiRestarted` |

Evidence is written to
`docs/incidents/evidence/<scenario>-<local timestamp>/` and each RCA links its run;
timestamps inside the captured files are UTC.
The harness restores `db` / `app`; the memory scenario intentionally triggers an
OOM kill and relies on `restart: unless-stopped`. See
[`docs/incidents/README.md`](docs/incidents/README.md) for the full index, safety
notes, and evidence layout.

## Deployment (Phase 6)

![Sentinel API - AWS architecture](docs/images/aws-architecture.png)

The same image runs on AWS: CloudFormation builds a dedicated VPC (public
ALB/Fargate subnets, private RDS subnets), RDS Postgres 16, ECR, two Fargate
tasks behind an ALB that health-checks `/ready`, SSM-injected secrets,
CloudWatch Logs, Container Insights, and five CloudWatch alarms. Full
architecture, costs (~$47/mo while running), and debugging notes:
[`docs/PHASE6.md`](docs/PHASE6.md).

```powershell
.\scripts\deploy.ps1                 # lint -> secrets -> Stack A -> push -> Stack B -> smoke -> evidence
.\scripts\deploy.ps1 -AlarmEmail you@example.com   # optional alarm notifications
.\scripts\teardown.ps1               # remove everything (~10 min)
```

Prerequisites: Docker Desktop running, AWS CLI configured for `us-east-1`.
Every successful deploy runs 11 smoke tests against the ALB URL and writes
proof to `docs/deploy/evidence/<timestamp>/`.

### Deployment evidence

Console captures from the live stack (deployed 2026-12-07 in `us-east-1`,
torn down after capture); machine-readable deploy proof lives in
[`docs/deploy/evidence/`](docs/deploy/evidence/).

**CloudFormation — both stacks `CREATE_COMPLETE`: `sentinel-infra`
(network and data layer) and `sentinel-app` (compute layer)**

![CloudFormation console: sentinel-app and sentinel-infra stacks both in CREATE_COMPLETE state](docs/images/evidence/cloudformation-stacks.png)

**ECS — `sentinel-cluster` active with 1 service and 2 Fargate tasks
running, Container Insights enabled**

![ECS console: sentinel-cluster overview showing 1 active service, 2 running tasks, Container Insights enabled](docs/images/evidence/ecs-cluster.png)

**Load balancer — `sentinel-alb` Active, internet-facing, across
2 Availability Zones**

![EC2 console: sentinel-alb in Active state, application type, internet-facing, spanning 2 Availability Zones](docs/images/evidence/alb-active.png)

**RDS — PostgreSQL instance `Available` in `us-east-1a`**

![RDS console: sentinel-infra-database instance Available, engine PostgreSQL, in us-east-1a](docs/images/evidence/rds-postgres.png)

**CloudWatch — all five project alarms in `OK` state** (CPU, memory,
unhealthy hosts, 5xx, p95 latency)

![CloudWatch console: five sentinel alarms (cpu-high, memory-high, unhealthy-hosts, target-5xx, latency-p95) all in OK state](docs/images/evidence/cloudwatch-alarms.png)

**Logs — structured JSON events in CloudWatch: one line per request,
expandable to show `request_id`, `level`, `status`, `duration_ms`**

![CloudWatch log events for sentinel-api: JSON lines including request_id trace-error-demo, with one row expanded to show method, path, status, level, and duration_ms](docs/images/evidence/cloudwatch-log-events.png)

## Endpoints

| Method | Path | Auth | Purpose |
|---|---|---|---|
| GET | `/health` | no | Liveness probe (process is up) |
| GET | `/ready` | no | Readiness probe (DB reachable) |
| POST | `/api/items` | no | Create an item |
| GET | `/api/items` | no | List items |
| GET | `/api/items/{id}` | no | Get one item |
| PUT | `/api/items/{id}` | no | Update an item |
| DELETE | `/api/items/{id}` | no | Delete an item |
| POST | `/auth/login` | no | Exchange username/password for a JWT |
| GET | `/auth/me` | yes | Current user from the bearer token |
| GET | `/debug/latency?ms=` | no | Sleep N ms (latency demos) |
| GET | `/debug/error` | no | Return HTTP 500 on purpose |
| GET | `/debug/memory?mb=&hold_seconds=&fill=` | no | Allocate and hold memory; `fill=true` forces resident pages (OOM demos) |
| GET | `/debug/db-fail` | no | Run a broken query (DB failure demos) |
| GET | `/metrics` | no | Prometheus exposition (not in OpenAPI) |

Write endpoints are intentionally open in Phase 0. Hardening them is part of the
security narrative: we capture the "before" state, then lock it down.

Debug endpoints are gated by `DEBUG=true` in `.env`.

## Auth example

```powershell
$token = (Invoke-RestMethod -Method Post -Uri http://localhost:8000/auth/login `
  -ContentType 'application/x-www-form-urlencoded' `
  -Body @{ username='admin'; password='changeme' }).access_token

Invoke-RestMethod -Uri http://localhost:8000/auth/me -Headers @{ Authorization = "Bearer $token" }
```

Demo credentials come from `.env` (`DEMO_ADMIN_USERNAME` / `DEMO_ADMIN_PASSWORD`) and
are seeded on first startup.

## Project layout

```
app/
  main.py          app factory, lifespan, table creation, admin seeding
  config.py        settings from environment
  db.py            engine, session, Base, get_db dependency
  models.py        Item and User tables
  schemas.py       request/response models
  security.py      hashing, JWT, current-user dependency
  metrics.py       Prometheus counters/histograms, middleware, exposition
  request_context.py request IDs, access logging
  logging_conf.py  JSON formatter, static fields, logging setup
  routers/         health, items, auth, debug
docker-compose.yml
Dockerfile
sentinel.py           host-side operator CLI
sentinel.cmd          Windows wrapper for sentinel.py
requirements-cli.txt  host-side CLI dependency
scripts/scan.ps1      before/after security scans (Dockerized)
scripts/incidents/    run-incident.ps1 break/fix harness
scripts/deploy.ps1    Phase 6: deploy the AWS stack (ECS Fargate + ALB)
scripts/teardown.ps1  Phase 6: remove the AWS stack, images, and secrets
infra/                Phase 6: CloudFormation templates (sentinel-infra, sentinel-app)
security/             Bandit + Trivy config
observability/
  prometheus/        scrape config + alert rules
  alertmanager/      alert routing
  loki/              log store config
  promtail/          Docker log shipper
  grafana/           datasources + dashboards
docs/SECURITY.md      threat model, controls, before/after evidence
docs/incidents/       incident index, RCA reports, captured evidence
docs/PHASE6.md        AWS architecture, deploy/teardown runbook, costs
docs/deploy/evidence/ per-deploy proof (stacks, service config, smoke tests)
requirements.weak.txt original unpinned deps (Phase 0 snapshot)
.env.example
```

## Safety notes

- `.env` is gitignored. Never commit real secrets.
- `SECRET_KEY` and the demo password are development-only values.
- `requirements.weak.txt` and the `sentinel-api:before` image tag preserve the
  Phase 0 state solely so the "before" scans are reproducible.
- Debug endpoints stay gated behind `DEBUG=true`; with `DEBUG=false`,
  `/debug/*` returns 404 — keep it `false` outside demos.
- Grafana's `admin`/`admin` login and the `observability` profile are local/dev-only;
  do not expose these ports publicly.
- Loki has no authentication in this local setup. Keep port `3100` and the
  observability stack off the public internet.
- `sentinel auth login` prints a JWT. Prefer `SENTINEL_TOKEN`, avoid pasting tokens
  into logs or chat, and never commit tokens or `.env` files.
- The Phase 5 incident harness is local/dev-only. `db-outage`, `app-down`, and
  `memory-pressure` stop or OOM the app; do not run them against a shared stack.
- Captured evidence can contain request IDs, local IPs, and container metadata.
  Review it before publishing screenshots or reports.
- The Phase 6 AWS stack costs ~$47/mo while running (ALB + 2 Fargate tasks +
  RDS). Tear it down with `.\scripts\teardown.ps1` when you are not demoing it.
- AWS secrets live in SSM SecureString parameters (`/sentinel/api/*`); never
  print them, and run teardown (without `-KeepSecrets`) when finished.
- The ALB is HTTP-only in this phase; put TLS (ACM) in front before any real
  traffic. Grafana/Loki/Prometheus ports stay local-only as before.

## License

MIT — see [LICENSE](LICENSE).
