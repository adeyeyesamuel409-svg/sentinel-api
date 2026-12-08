# INC-XXX: <short title>

| Field | Value |
|---|---|
| Incident ID | INC-XXX |
| Date (UTC) | YYYY-MM-DD |
| Severity | SEV-? (simulated) |
| Status | Resolved |
| Environment | Local Docker Compose |
| Detected by | Prometheus alert `<AlertName>` |
| Time to detect | ~N s |
| Time to recover | ~N s |
| Evidence | `evidence/<dir>/` |

## Summary

One paragraph: what broke, who/what was affected, how it was detected, and how it
was restored.

## Impact

- User impact:
- Scope:
- Data impact:
- Duration:

## Timeline (UTC)

| Time | Event |
|---|---|
| HH:MM:SS | Scenario started; baseline healthy |
| HH:MM:SS | Fault injected |
| HH:MM:SS | Primary signal observed |
| HH:MM:SS | Alert firing |
| HH:MM:SS | Recovery started |
| HH:MM:SS | Readiness restored |
| HH:MM:SS | Alert resolved |

## Detection

- Alert and expression:
- Metrics:
- Logs (Loki query):
- Container/runtime evidence:

## Root cause

What changed, why the system failed, and why the failure surfaced the way it did.

## Resolution

What restored service, how recovery was verified, and how long it took.

## Prevention and follow-up

- [ ] Concrete engineering change
- [ ] Alert/runbook change
- [ ] Test or guardrail
- [ ] Documentation update

## Lessons learned

What worked, what was noisy, and what to change next time.
