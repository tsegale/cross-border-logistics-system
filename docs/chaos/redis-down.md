# Redis down

**Hypothesis.** Without Redis the money routes, bookings included, fail closed with 503: no request goes unbudgeted, and nothing else is affected.

**Fault.** `docker compose stop redis` for 60 s. The gateway keeps its rate-limit budgets in Redis.

**What happened.** The money routes, bookings included, failed closed: 63 of 66 bookings were refused with 503. The
3 that succeeded completed in the first 2 s of the window, while Redis was still stopping (the longest stretch
without a booking was 64 of 66 s). Nothing behind the gateway noticed: waiting for payment stayed at 0 or 1, and
bookings resumed 4 s after Redis was back.

**Verdict.** The hypothesis held. Failing closed is the decision of ADR 0017: a budget that cannot be checked is not
granted. The cost is that a Redis outage is a booking outage. The booking SLO counts logistics' answers, so it does not see
refusals the gateway makes itself; the gateway's own 5xx are what `GatewayUpstreamErrors` counts.

## Measured

### Run 46565629806

Intel Xeon Platinum 8573C, 4 vCPUs, 15,982 MiB. Fault: Redis stopped for 60 s, 66 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 38 ms | 1 s | none |
| During the fault | 3 of 66 | 118 ms | 64 s | 503 Service Unavailable: 63 |
| After it | 16 of 16 | 38 ms | 1 s | none |

- Waiting for payment, peak: 1 in the steady state, 0 during the fault,
  1 after it.
- Recovered (five bookings in a row) 4 s after the fault was removed.
- Settled: 49 BOOKED, 0 unsettled.
- Auditor: every invariant holds.

### Run 46553004013

Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB. Fault: Redis stopped for 60 s, 66 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 33 ms | not measured | none |
| During the fault | 3 of 66 | 88 ms | not measured | 503 Service Unavailable: 63 |
| After it | 15 of 15 | 30 ms | not measured | none |

- Waiting for payment, peak: 1 in the steady state, 0 during the fault,
  0 after it.
- Recovered (five bookings in a row) 4 s after the fault was removed.
- Settled: 48 BOOKED, 0 unsettled.
- Auditor: every invariant holds.
