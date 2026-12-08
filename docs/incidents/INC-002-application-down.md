# INC-002: Application container stopped

| Field | Value |
|---|---|
| Incident ID | INC-002 |
| Date (UTC) | 2026-12-06 |
| Severity | SEV-2 (simulated; SEV-1 in production) |
| Status | Resolved |
| Environment | Local Docker Compose |
| Detected by | `SentinelApiDown` |
| Time to detect | ~70 s after the container stopped |
| Time to recover | ~3.1 s after the container started |
| Evidence | [`evidence/app-down-20261206-010631/`](evidence/app-down-20261206-010631/) |

## Summary

The API container was stopped, so Prometheus could not scrape `/metrics`. After
the 1-minute `for` window, `SentinelApiDown` fired. Starting the container
restored `/ready` in 3.1 s; `SentinelApiDown` cleared 30.1 s later. The restart
also triggered the new `SentinelApiRestarted` warning, which is expected.

## Impact

- Complete API outage for the duration of the stop: `/health`, `/ready`, items,
  auth, and metrics were unreachable.
- No data loss; PostgreSQL stayed up.
- Simulated local duration: about 78 s of downtime (stop to ready), plus alert
  resolution time.

## Timeline (UTC)

| Time | Event |
|---|---|
| 07:06:31 | Scenario started; baseline healthy, no active alerts |
| 07:06:32.77 | `docker compose stop app` |
| 07:06:40 | `SentinelApiDown` marked pending (`activeAt`) |
| 07:07:50.4 | Script observed `SentinelApiDown` firing; started `app` |
| 07:07:54.46 | `/ready` returned 200 (3.1 s after start) |
| 07:08:10 | `SentinelApiRestarted` pending (expected: process restart) |
| 07:08:24.6 | `SentinelApiDown` resolved (30.1 s after readiness) |
| after 07:10 | `all-alerts-resolved.json` confirmed a clean alert state |

## Detection

- **Alert:** `SentinelApiDown` — `up{job="sentinel-api"} == 0` for 1 m,
  severity `critical`.
- **Metrics:** the Prometheus target disappeared; `up=0`.
- **Container state:** `docker compose ps` showed the app stopped; no app logs
  were produced while it was down.
- **Restart signal:** `SentinelApiRestarted` — `changes(process_start_time_seconds
  {job="sentinel-api"}[2m]) > 0` for 30 s, severity `warning` (added in Phase 5).

Relevant evidence:

- `alert-sentinel-api-down.json`
- `app-stop-docker-ps.txt`
- `app-stop-app-logs.txt`
- `resolved-alerts.json`
- `all-alerts-resolved.json`

## Root cause

The app container was intentionally stopped. There was no process to serve
requests or expose metrics, so Prometheus marked the target down. The failure was
a hard outage rather than a partial dependency failure.

## Resolution

`docker compose start app` restored the container. The app reconnected to the
still-running database, and `/ready` returned 200 after 3.1 s. `SentinelApiDown`
cleared after the next evaluation. The restart warning is expected and is useful
for catching quick restarts that `SentinelApiDown` can miss.

## Prevention and follow-up

- [ ] Keep `restart: unless-stopped` and the container healthcheck.
- [ ] Add Alertmanager routing to a real receiver for `critical` alerts.
- [x] In production, run more than one task behind the ALB and use target-group
      health checks plus an ECS deployment circuit breaker. Done in Phase 6:
      `desiredCount=2` behind the ALB, target-group health checks on `/ready`,
      and a deployment circuit breaker with rollback. The breaker proved itself
      during deployment — it fired twice on task-start failures and rolled the
      stack back instead of leaving a broken service; evidence in
      `docs/deploy/evidence/20261207-031453/ecs-service.json`.
- [ ] Add a synthetic canary that checks `/ready` independently of Prometheus.
- [ ] Keep `SentinelApiRestarted` for quick restart/crash detection; document
      that it is expected during normal deploys.
- [ ] Link this RCA from the alert runbook.

## Lessons learned

- `up == 0` is simple and reliable for a full outage, but the 1-minute `for`
  window means fast crashes need a second signal.
- The restart alert now fills the gap for OOMs and crash loops.
- Stopping a container is a clean way to test alert routing and on-call response.
