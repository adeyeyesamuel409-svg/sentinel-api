# INC-004: Latency spike from intentional 1-second responses

| Field | Value |
|---|---|
| Incident ID | INC-004 |
| Date (UTC) | 2026-12-06 |
| Severity | SEV-3 (simulated) |
| Status | Resolved |
| Environment | Local Docker Compose |
| Detected by | `HighLatencyP95` |
| Time to detect | ~130 s after the slow requests began |
| Time to recover | ~200 s after the alert fired (window rollover) |
| Evidence | [`evidence/latency-spike-20261206-013217/`](evidence/latency-spike-20261206-013217/) |

Before the probe-filter/seed changes:
[`evidence/latency-spike-20261206-005239/`](evidence/latency-spike-20261206-005239/).

## Summary

Thirty sequential requests to `/debug/latency?ms=1000` added 1-second responses
to the latency histogram. The p95 estimate rose to **2.297 s**, above the 500 ms
threshold. `HighLatencyP95` fired after its 2-minute `for` window and resolved
after the 5-minute histogram window rolled over. Probe paths are excluded from the
alert, but debug paths remain included for this demo.

## Impact

- Slow responses for the affected requests; no errors and no data loss.
- In production this would consume worker threads/connections and risk queueing.
- Simulated duration: about 5.5 minutes from first slow request to alert
  resolution.

## Timeline (UTC)

| Time | Event |
|---|---|
| 07:32:17 | Scenario started; baseline healthy, no active alerts |
| 07:32:19–07:32:49.7 | 30 × `/debug/latency?ms=1000` completed |
| 07:32:25 | `HighLatencyP95` marked pending (`activeAt`) |
| 07:34:30.2 | Script observed the alert firing; p95 **2.297 s** |
| 07:37:50.5 | `HighLatencyP95` resolved (200.2 s after firing) |
| 07:37:50.5 | Clean alert snapshot written |

## Detection

- **Alert:** `HighLatencyP95` — `histogram_quantile(0.95, ...)` > 0.5 for 2 m,
  severity `warning`.
- **Metrics:** `http_request_duration_seconds` histogram; 30 requests were
  recorded on `/debug/latency`.
- **Logs:** access logs for `/debug/latency` show 200 responses with durations
  around 1 s and unique request IDs.

Relevant evidence:

- `alert-high-latency-p95.json`
- `latency-spike-metrics.txt`
- `latency-spike-logs.json`
- `resolved-alerts.json`

## Root cause

The endpoint intentionally sleeps for 1 second. Thirty requests in ~31 s kept the
5-minute p95 above 500 ms. The reported p95 of 2.297 s is the histogram estimate
for the mixed population, not the exact per-request latency.

The histogram series is seeded at startup so a burst immediately after a restart
is observable. Probe routes (`/health`, `/ready`, `/metrics`) are excluded from
this alert; `/debug/*` stays included for the local demo.

## Resolution

The load generator stopped. The alert resolved after the slow samples aged out of
the 5-minute histogram window and the `for: 2m` condition cleared.

## Prevention and follow-up

- [x] Exclude `/health`, `/ready`, and `/metrics` from `HighLatencyP95`.
- [x] Seed histogram series for known routes at startup.
- [ ] Add per-route latency panels and SLOs so `/debug/latency` cannot dominate a
      production p95.
- [ ] Exclude debug/probe routes from production latency SLOs.
- [ ] Add request timeouts and bounded concurrency; protect worker threads from
      slow dependencies.
- [ ] Run a short load test to establish a realistic latency budget.

## Lessons learned

- A 2-minute `for` plus a 5-minute window makes latency alerts slow to fire and
  slow to clear; choose windows based on the SLO and traffic.
- Global p95 hides which route is slow; route-level visibility is necessary.
- The alert value is a histogram estimate, so the RCA should describe it as such.
- Probe filtering removes false latency alerts while keeping debug demos useful.
