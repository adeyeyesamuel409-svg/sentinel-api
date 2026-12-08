# INC-005: Memory pressure causes OOM kill and automatic restart

| Field | Value |
|---|---|
| Incident ID | INC-005 |
| Date (UTC) | 2026-12-06 |
| Severity | SEV-2 (simulated) |
| Status | Resolved |
| Environment | Local Docker Compose |
| Detected by | Docker `oom` event, exit 137, and `SentinelApiRestarted` |
| Time to detect | ~2 s (OOM event); alert at ~50 s |
| Time to recover | ~7 s to readiness; ~10 s from allocation to ready |
| Evidence | [`evidence/memory-pressure-20261206-010303/`](evidence/memory-pressure-20261206-010303/) |

## Summary

A request to `/debug/memory?mb=1200&fill=true&hold_seconds=5` allocated 1.2 GB
inside the app process. The container has a **512 MiB memory limit** and a
**512 MiB swap limit**, so the cgroup OOM killer terminated the process. Docker's
`restart: unless-stopped` policy restarted the container automatically; `/ready`
returned 200 about 7 s after the connection reset. The new
`SentinelApiRestarted` alert detected the restart. `SentinelApiDown` did not fire
because the restart was faster than its 1-minute `for` window.

## Impact

- Brief unavailability while the process was killed and restarted.
- The in-flight `/debug/memory` request was lost (curl reported status 0).
- No data loss; PostgreSQL stayed up.
- Simulated duration: about 10 s from allocation to readiness, plus alert time.

## Timeline (UTC)

| Time | Event |
|---|---|
| 07:03:03 | Scenario started; baseline healthy, no active alerts |
| 07:03:04.7 | 1,200 MB allocation request sent |
| 07:03:06.7 | curl returned status 0 (connection reset) |
| 07:03:06.91 | Docker event: `oom` |
| 07:03:07.43 | Docker event: `die`, `exitCode=137` |
| 07:03:07.82 | Docker event: `start` (automatic restart) |
| 07:03:13.7 | `/ready` returned 200 |
| 07:03:25 | `SentinelApiRestarted` marked pending (`activeAt`) |
| 07:04:03.9 | Script observed the alert firing |
| later | `restart-alert-resolved-alerts.json` confirmed the alert cleared |

## Detection

- **Runtime:** `docker events` showed `oom`, `die` with `exitCode=137`, and
  `start` for `sentinel-api-app-1`.
- **Container state:** `RestartCount=1`; `OOMKilled` is `false` after the restart
  because the state was reset, so the events are the durable evidence.
- **Alert:** `SentinelApiRestarted` — `changes(process_start_time_seconds
  {job="sentinel-api"}[2m]) > 0` for 30 s, severity `warning`.
- **Gap:** `SentinelApiDown` (`up == 0` for 1 m) missed the quick restart. The
  restart alert was added as part of this incident's follow-up.

Relevant evidence:

- `memory-request.txt`
- `memory-after-docker-events.jsonl`
- `memory-after-app-inspect.json`
- `alert-sentinel-api-restarted.json`
- `restart-alert-resolved-alerts.json`

## Root cause

The debug endpoint allocated 1,200 MB of filled bytearrays in the app process. The
container's memory + swap limit is 1 GiB (512 MiB + 512 MiB), so the kernel OOM
killer terminated the process. Docker restarted it because the Compose service
uses `restart: unless-stopped`.

### Reproduction note

The first attempt used `mb=600` with zero-filled pages and returned HTTP 200; no
OOM occurred. See
[`evidence/memory-pressure-20261206-005822/`](evidence/memory-pressure-20261206-005822/).
600 MB was below the 1 GiB memory+swap limit, and zero-filled pages were not fully
resident. The successful run used `mb=1200&fill=true` to exceed the limit and force
resident pages.

## Resolution

The container restarted automatically. `/ready` and `/health` returned 200, and
the restart alert cleared after its 2-minute window. No manual app restart was
needed.

## Prevention and follow-up

- [x] Keep `/debug/*` disabled outside demos (`DEBUG=false`) — verified in the
      Phase 6 smoke test (`GET /debug/error` returns 404 through the ALB).
- [ ] Keep memory and PID limits; review whether the 512 MiB + swap budget matches
      the expected working set.
- [x] Add container memory metrics (cAdvisor locally; ECS Container Insights in
      Phase 6) and alert on working-set growth before OOM. Done in Phase 6:
      Container Insights enabled on `sentinel-cluster` plus a
      `sentinel-memory-high` alarm (MemoryUtilization > 80% for 2 min); evidence
      in `docs/deploy/evidence/20261207-031453/ecs-cluster.json` and
      `alarms.json`.
- [ ] Keep `SentinelApiRestarted` to catch OOMs and crash loops that
      `SentinelApiDown` misses.
- [ ] Add a heap/working-set investigation runbook for repeated restarts.
- [ ] Load-test the real endpoints and set a memory budget based on measured p95.

## Lessons learned

- An OOM kill can be invisible to a 1-minute `up` alert; restart detection is
  necessary.
- `docker inspect` resets `OOMKilled` after a restart, so capture `docker events`
  or a restart counter as evidence.
- Zero-filled allocations are a poor OOM trigger; fill the pages and exceed the
  combined memory+swap limit.
