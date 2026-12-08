# INC-001: Database outage causes readiness failure

| Field | Value |
|---|---|
| Incident ID | INC-001 |
| Date (UTC) | 2026-12-06 |
| Severity | SEV-2 (simulated) |
| Status | Resolved |
| Environment | Local Docker Compose |
| Detected by | `DatabaseNotReady` |
| Time to detect | ~45 s after the readiness probe was marked unhealthy |
| Time to recover | ~3.1 s after the database was started |
| Evidence | [`evidence/db-outage-20261206-012019/`](evidence/db-outage-20261206-012019/) |

Before-fix run: [`evidence/db-outage-20261206-004430/`](evidence/db-outage-20261206-004430/).

## Summary

The PostgreSQL container was stopped while the API stayed running. The next
`/ready` probe took **7.3 s** to fail and returned **HTTP 503**, setting
`sentinel_db_up=0`. Prometheus raised `DatabaseNotReady` (critical). The database
was restarted, `/ready` returned 200 within 3.1 s, and the alert cleared 40.1 s
later. After the probe-filter fix, the same failure produced **only**
`DatabaseNotReady`; the earlier run's collateral `HighErrorRate` and
`HighLatencyP95` alerts no longer fired.

## Impact

- The API process stayed alive, but it was **not ready to serve DB-backed
  traffic**. `/health` remained 200.
- Readiness-dependent clients (in production, the ALB/ECS target group) should
  have removed the task from rotation.
- No data loss and no schema damage; this was a dependency outage, not corruption.
- Local/simulated duration: about 100 s from stop to alert resolution.

## Timeline (UTC)

| Time | Event |
|---|---|
| 07:20:19 | Scenario started; baseline `/health` and `/ready` both 200, no alerts |
| 07:20:20.8 | `docker compose stop db` |
| 07:20:30.7 | `/ready` returned 503 `{"status":"not ready"}` after **7301.49 ms** |
| 07:20:40 | `DatabaseNotReady` marked pending (`activeAt`) |
| 07:21:16.6 | Script observed `DatabaseNotReady` firing; started `db` |
| 07:21:20.5 | `/ready` returned 200 (3.1 s after `db` start) |
| 07:22:00.7 | `DatabaseNotReady` resolved (40.1 s after recovery) |
| 07:22:00.8 | Clean alert snapshot written |

## Detection

- **Alert:** `DatabaseNotReady` — `sentinel_db_up{job="sentinel-api"} == 0` for
  30 s, severity `critical`.
- **Probe:** `/ready` returned 503 with `{"status":"not ready"}`. The access log
  recorded `status=503`, `duration_ms=7301.49`, `level=ERROR`, logger
  `sentinel.access`.
- **Metrics:** `sentinel_db_up 0`.
- **Alert filter:** `HighErrorRate` and `HighLatencyP95` now exclude
  `/health`, `/ready`, and `/metrics`, so the readiness 503 and slow probe did not
  create collateral alerts in the after-fix run.

Relevant evidence:

- `alert-database-not-ready.json`
- `db-stop-ready.txt`
- `db-stop-logs.json`
- `db-stop-metrics.txt`
- `db-stop-alerts.json` (only `DatabaseNotReady`)
- `resolved-alerts.json` (empty)

## Root cause

The database was intentionally stopped. The API's readiness check performs a real
DB query, so the connection attempt blocked until it failed. The app correctly
reported `503 not ready` and set `sentinel_db_up=0`. The primary cause is the
unavailable dependency.

A contributing factor remains the **~7.3 s readiness failure time**. A dedicated
`NullPool` readiness engine and `connect_timeout=2` were added, but the observed
latency did not drop in this Docker Desktop environment. The connection attempt
appears to spend the time below libpq's connect timeout (address resolution /
network behavior), so this is documented as a follow-up rather than claimed as
fixed.

## Resolution

`docker compose start db` restored the dependency. `/ready` succeeded in 3.1 s.
`DatabaseNotReady` cleared 40.1 s after recovery. No app restart was required.

## Prevention and follow-up

- [x] Exclude `/health`, `/ready`, and `/metrics` from `HighErrorRate` and
      `HighLatencyP95`; verified in the after-fix run.
- [x] Add `connect_timeout=2` and a dedicated `NullPool` readiness engine.
- [ ] Investigate the remaining ~7.3 s readiness stall (Docker DNS/TCP behavior);
      consider an application-level timeout around the readiness query.
- [ ] Keep a dedicated readiness alert (`DatabaseNotReady`) and add a runbook link.
- [ ] Add retry/backoff for transient DB failures, but fail readiness quickly for
      hard outages.
- [x] In Phase 6, make the ALB/ECS target-group health check use `/ready` with a
      timeout that matches the probe budget. Done: the AWS target group checks
      `/ready` every 30s (5s timeout, healthy/unhealthy 2/3, 60s ECS health-check
      grace period); evidence in
      `docs/deploy/evidence/20261207-031453/target-group.json`.
- [ ] Load-test the readiness path with the DB down.

## Lessons learned

- Readiness is a first-class signal; it caught the dependency failure while
  `/health` stayed green.
- Low-traffic ratio alerts are sensitive: one 503 can dominate `HighErrorRate`.
  Excluding probe routes removed the noise.
- Slow failure modes are still failures; a 7.3 s readiness timeout is too slow for
  a tight probe budget.
- Alert coupling is useful evidence, but production rules should separate probe
  traffic from user traffic.
