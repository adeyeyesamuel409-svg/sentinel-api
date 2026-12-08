# Incident Response Evidence

This directory contains scripted, local break/fix scenarios for Sentinel API. The
goal is to exercise the full loop:

1. Inject a controlled fault.
2. Detect it with Prometheus alerts.
3. Diagnose with metrics, logs, and container state.
4. Recover the service.
5. Write an RCA and prevention items.

These are **simulations**, not production outages. The app runs locally in Docker
Compose with `DEBUG=true`; the fault-injection endpoints are disabled outside demos.

## Incident index

| ID | Scenario | Injection | Primary signal | RCA |
|---|---|---|---|---|
| INC-001 | Database outage | `docker compose stop db` | `DatabaseNotReady`, `/ready` 503 | [INC-001](INC-001-database-outage.md) |
| INC-002 | Application down | `docker compose stop app` | `SentinelApiDown` | [INC-002](INC-002-application-down.md) |
| INC-003 | Error-rate spike | 50x `/debug/error` | `HighErrorRate`, Loki `level=ERROR` | [INC-003](INC-003-error-rate-spike.md) |
| INC-004 | Latency spike | 30x `/debug/latency?ms=1000` | `HighLatencyP95` | [INC-004](INC-004-latency-spike.md) |
| INC-005 | Memory pressure / OOM | `/debug/memory?mb=1200&fill=true&hold_seconds=5` | Docker `oom` / exit 137, `SentinelApiRestarted` | [INC-005](INC-005-memory-pressure-oom.md) |

## Reproduce

Prerequisites: Docker Desktop, the app + DB running, and the observability profile
up:

```powershell
docker compose --profile observability up -d
```

Run a scenario from the repo root:

```powershell
.\scripts\incidents\run-incident.ps1 -Scenario db-outage
.\scripts\incidents\run-incident.ps1 -Scenario app-down
.\scripts\incidents\run-incident.ps1 -Scenario error-spike
.\scripts\incidents\run-incident.ps1 -Scenario latency-spike
.\scripts\incidents\run-incident.ps1 -Scenario memory-pressure
```

The script:

- checks the app, Prometheus, and Loki are reachable;
- captures a baseline;
- injects the fault;
- waits for the expected alert;
- captures Prometheus, Loki, `/metrics`, and Docker evidence;
- restarts `db` / `app` where applicable;
- writes `summary.json` and `timeline.txt` under
  `docs/incidents/evidence/<scenario>-<local timestamp>/`; timestamps inside the
  files are UTC.

`memory-pressure` is destructive by design: the app process is OOM-killed and
restarted by Docker's `restart: unless-stopped` policy. The script waits for
readiness and the restart alert.

## Evidence layout

Each run writes:

- `baseline-*` — pre-incident state;
- `*-alerts.json`, `*-rules.json` — Prometheus snapshots;
- `*-metrics.txt` — `/metrics` snapshot;
- `*-logs.json` — Loki query result;
- `timeline.txt` — UTC timestamped actions;
- `summary.json` — alert, timings, recovery status;
- scenario-specific files such as `db-stop-ready.txt`, `trace-request.txt`,
  `memory-after-docker-events.jsonl`, and `memory-after-app-inspect.json`.

The RCA timestamps are UTC and come from these files.

The RCAs link the most recent verified run. Some incidents keep before/after runs:
`INC-001`, `INC-003`, and `INC-004` show the monitoring fixes in context.
Exploratory runs are kept too; if a baseline snapshot already contains an alert,
that run was taken while a prior incident was still clearing. The RCA links the
authoritative run, and the timestamped directories show the full history.

## Notes on alert coupling and fixes

The scenarios run against the real alert rules, so one incident can create
collateral alerts. Before the Phase 5 fixes, `INC-001`'s `/ready` 503 counted
toward `HighErrorRate`, and the slow readiness probe counted toward
`HighLatencyP95`. The rules now exclude `/health`, `/ready`, and `/metrics`; the
after-fix run produced only `DatabaseNotReady`.

`INC-003` also exposed a counter first-sample blind spot: a burst immediately
after an app restart could create the counter series and be invisible to `rate()`.
`app/metrics.py` now seeds zero-valued counter and histogram series for known
routes/statuses at startup, and the after-fix run detected the burst.

The clean final state for each run is captured as `all-alerts-resolved.json` or
`resolved-alerts.json` where available.

## Template

Use [TEMPLATE.md](TEMPLATE.md) for a new incident. Keep evidence immutable; add
new runs as new timestamped directories rather than editing old ones.

## Safety

- Run only against the local Compose stack.
- Do not run against a shared environment.
- Keep `DEBUG=false` outside demos; `/debug/*` is then 404.
- `run-incident.ps1` only stops `db` / `app`; it does not touch the observability
  containers.
- The script restores `db` / `app` in a `finally` block, but verify with
  `docker compose ps` after an interrupted run.
