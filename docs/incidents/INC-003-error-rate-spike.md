# INC-003: Error-rate spike and a counter first-sample blind spot

| Field | Value |
|---|---|
| Incident ID | INC-003 |
| Date (UTC) | 2026-12-06 |
| Severity | SEV-3 (simulated) |
| Status | Resolved |
| Environment | Local Docker Compose |
| Detected by | `HighErrorRate` and Loki `level=ERROR` |
| Time to detect | ~70 s after the burst |
| Time to recover | ~135 s after the load stopped (50 s after the alert fired) |
| Evidence | [`evidence/error-spike-20261206-012942/`](evidence/error-spike-20261206-012942/) |

Related runs:

- Before the probe-filter fix:
  [`evidence/error-spike-20261206-005017/`](evidence/error-spike-20261206-005017/)
- Regression after the filter, before metric seeding:
  [`evidence/error-spike-20261206-012324/`](evidence/error-spike-20261206-012324/)

## Summary

Fifty requests to `/debug/error` produced 500s in under two seconds. After probe
routes were excluded from `HighErrorRate`, the 5xx share was **100%** and the alert
fired. A traceable request with `X-Request-ID: incident-error-spike` was visible in
Loki with `level=ERROR`, `logger=sentinel.access`, and status 500. The alert
resolved 50.1 s after it fired, about 135 s after the burst, as the 2-minute rate
window rolled over.

The after-fix run also caught a second problem: if the app restarts and the very
first `/debug/error` requests create the counter series, `rate()` sees no increase
because the first sample already contains the burst. The fix seeds zero-valued
counter and histogram series for known routes/statuses at startup. The regression
run (`error-spike-20261206-012324`) demonstrates the miss; the seeded run
(`error-spike-20261206-012942`) demonstrates detection.

## Impact

- Users would have seen 5xx responses for the affected endpoint.
- No data loss; the errors were intentional and confined to `/debug/error`.
- Simulated duration: about 2 minutes from burst to resolution.

## Timeline (UTC) — after-fix run

| Time | Event |
|---|---|
| 07:29:42 | Scenario started; baseline healthy, no active alerts |
| 07:29:43.1 | 50 `/debug/error` requests sent |
| 07:29:44.9 | Traceable request returned 500 |
| 07:29:55 | `HighErrorRate` marked pending (`activeAt`) |
| 07:31:10.4 | Script observed the alert firing; 5xx rate **100%** |
| 07:32:00.5 | `HighErrorRate` resolved (50.1 s after firing) |
| 07:32:00.5 | Clean alert snapshot written |

## Detection

- **Alert:** `HighErrorRate` — 5xx share > 5% for 1 m, severity `warning`.
- **Metrics:** `http_requests_total{status="500",path="/debug/error"}` increased
  by the burst. Probe paths are excluded from the rule.
- **Logs:** Loki query
  `{service="sentinel-api"} |= "incident-error-spike"` returned:

  ```json
  {
    "message": "request failed",
    "request_id": "incident-error-spike",
    "method": "GET",
    "path": "/debug/error",
    "status": 500,
    "duration_ms": 0.9,
    "level": "ERROR",
    "logger": "sentinel.access"
  }
  ```

Relevant evidence:

- `alert-high-error-rate.json`
- `error-spike-metrics.txt`
- `error-spike-logs.json`
- `trace-request.txt`
- `resolved-alerts.json`

## Root cause

The `/debug/error` endpoint intentionally raises HTTP 500. A burst of 50 requests
in under two seconds pushed the non-probe 5xx ratio over the 5% threshold for the
2-minute rate window. The access logger correctly emitted 5xx at `ERROR` with the
request ID, making the failure traceable without adding high-cardinality Loki
labels.

The regression run exposed a metric lifecycle issue: after an app restart, the
first sample of a previously unseen counter series is treated as the baseline, so
`rate()` cannot see the burst that created the series. The fix is
`_seed_metrics()` in `app/metrics.py`, which creates zero-valued counter and
histogram series for known routes/statuses at startup.

## Resolution

The load generator stopped. The alert cleared 50.1 s after firing when the rate
window no longer exceeded the threshold. The permanent fix seeds known metric
series so a burst immediately after a restart is observable.

## Prevention and follow-up

- [x] Exclude `/health`, `/ready`, and `/metrics` from `HighErrorRate`.
- [x] Seed zero-valued counter and histogram series for known routes/statuses at
      startup.
- [ ] Keep `/debug/*` behind `DEBUG=true`; confirm it returns 404 in non-dev.
- [ ] Add an Alertmanager route for `HighErrorRate` with a runbook link.
- [ ] Add exception-stack logging for real 5xx handlers; keep the access log's
      `request_id` as the correlation key.
- [ ] Add a smoke check that asserts non-zero metric series exist after startup.

## Lessons learned

- The request ID round-trip works: one header value traces the failure from
  client to Loki.
- Counter series created by the first burst are invisible to `rate()`; pre-seed
  known series or use a metric design that does not depend on first-sample
  creation.
- Probe traffic must not share the user-facing error-rate rule; one readiness 503
  can dominate a low-traffic ratio.
- The first run was contaminated by the previous DB outage's 503; the clean runs
  above were taken after all alerts cleared.
