# Security Baseline (Phase 1)

This document records the **before/after** hardening evidence for Sentinel API.
Scans are reproducible with `scripts/scan.ps1`; raw output lives in `docs/security/`.

## Threat model (local)

| Asset | Risk | Control |
|---|---|---|
| Container host | Privilege escalation from app | Non-root user, `cap_drop: ALL`, `no-new-privileges` |
| App filesystem | Runtime tampering | `read_only` rootfs + small `tmpfs` for `/tmp` |
| Database | Direct host access / lateral movement | No host port, internal `backend` network |
| Dependencies | Known CVEs | Pinned versions, multi-stage slim base, Trivy + pip-audit |
| Source tree | Leaked secrets | Gitleaks (local + pre-commit) |
| Python code | Insecure patterns | Bandit |
| Resources | Memory/CPU exhaustion | `mem_limit`, `pids_limit` |
| Logs | Disk exhaustion | json-file rotation (10 MB x 3) |

## Controls applied

- **Image**: `python:3.12-slim-trixie` (same Debian 13 OS as the original, but slim) instead of full `python:3.12`; multi-stage build so compilers never reach runtime.
- **Runtime packages**: dependencies are installed into `/opt/deps` with `pip --target`; there is no venv, `pip`, or `setuptools` in the runtime image.
- **User**: dedicated `appuser` (UID/GID 10001), `HOME=/tmp`.
- **Filesystem**: root filesystem read-only; only `/tmp` writable (`noexec`, `nosuid`, 64 MB).
- **Capabilities**: all Linux capabilities dropped; `no-new-privileges:true`.
- **Network**: DB is not published to the host; it lives on an `internal` network reachable only by the app.
- **Dependencies**: direct dependencies pinned in `requirements.txt`; original unpinned list preserved as `requirements.weak.txt` for the "before" scan.
- **Health**: container `HEALTHCHECK` hits `/health`.
- **Scanning**: Trivy (image CVEs), pip-audit (Python deps), Bandit (SAST), Gitleaks (secrets).

## Before/after evidence

| Scan | Before | After | Notes |
|---|---|---|---|
| Trivy (CRITICAL/HIGH) | **244** (5 CRITICAL / 239 HIGH) | **47** (0 CRITICAL / 47 HIGH) | 46 `affected` + 1 `fix_deferred`; no fixed versions upstream |
| pip-audit | 0 known vulns | 0 known vulns | unpinned list resolved to current latest |
| Bandit | 0 issues | 0 issues | 275 lines of code |
| Gitleaks | 0 leaks | 0 leaks | 710 KB scanned, no secrets |
| Image base | `python:3.12` (Debian 13.8) | `python:3.12-slim-trixie` (Debian 13.8) | |
| Runtime packages | full image + venv | `/opt/deps` only (no pip/setuptools) | |
| Container user | `appuser` (writable rootfs) | `appuser` UID 10001 (read-only rootfs) | |
| DB host port | `5434:5432` | none (internal only) | |

## Residual risk

The after scan reports **47 HIGH** vulnerabilities in Debian 13.8 base packages.
At scan time **none had a fixed version available**: 46 are `affected` and 1 is
`fix_deferred`. They cluster in `util-linux`, `libc`, `libsqlite3`, and related
base OS packages that the Python runtime depends on.

Compensating controls already in place: non-root runtime, read-only rootfs, all
capabilities dropped, `no-new-privileges`, internal-only database network, minimal
package set, and no package manager in the runtime. Rebuild regularly with
`docker compose build --pull` to pick up base-image patches, and re-run
`scripts/scan.ps1 after` to track movement.

Scan metadata: `sentinel-api-app:latest` (`sha256:3e5165a4...`), scanned 2026-12-05
with `aquasec/trivy:latest`. Raw output: `docs/security/after-trivy.txt`.

## Reproduce

```powershell
# BEFORE (on the weak image, prior to rebuild)
.\scripts\scan.ps1 before

# Rebuild hardened image (add --pull to pick up base-image patches)
docker compose build --no-cache

# AFTER
.\scripts\scan.ps1 after
```

## Accepted risks (local dev)

- Secrets are injected via `.env` / environment variables. **Phase 6 closes
  this on AWS**: the four secrets live in SSM SecureString parameters, are
  injected into tasks at start by the execution role, and never appear in the
  image, the template, or git (see [`PHASE6.md`](PHASE6.md)).
- TLS terminates at the ALB in the cloud — **currently HTTP only** in Phase 6;
  an ACM certificate is the documented follow-up. Local traffic to
  `localhost:8000` is plaintext HTTP.
- The demo admin is seeded on startup for the break/fix scenarios; production
  would provision users out-of-band. On AWS its password is a generated
  SecureString, not `changeme`.

## Cloud controls (Phase 6)

| Asset | Risk | Control |
|---|---|---|
| Network | Public exposure of app/DB | Dedicated VPC; DB in private subnets, not publicly accessible |
| App port | Direct internet access | Security-group chain: internet → ALB:80 → tasks:8000 → RDS:5432 |
| Secrets | Leakage via git/image/task def | SSM SecureString, execution-role-only reads, dynamic reference for the RDS password |
| Debug endpoints | Fault injection in the cloud | `DEBUG=false` in the task definition (`/debug/*` returns 404, smoke-tested) |
| Image supply chain | Unscanned/unpinned images | ECR scan-on-push, immutable unique tags, pinned base image from Phase 1 |
| Deployments | Bad release left running | ECS deployment circuit breaker with rollback (fires automatically on failed tasks) |
| IAM | Over-privileged task | Empty task role; execution role limited to ECR pull, log write, secret read |
| Monitoring | Blind spots in the cloud | Container Insights, ALB metrics, 5 CloudWatch alarms → SNS |
