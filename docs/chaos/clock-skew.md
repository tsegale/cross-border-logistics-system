# Banking's clock ahead

**Hypothesis.** A banking clock beyond the token tolerance refuses tokens (401), so payments wait; no money moves on a wrong time, and all settle when the clock is right.

**Fault.** banking-service restarted with its clock 120 s ahead (`BANKING_CLOCK_OFFSET`, its injected `Clock` and
the token validator's) for 90 s, then restarted with the right time.

**What happened.** Customers were not affected: they book through logistics. Payments queued: shipments waiting for
payment peaked at 12 and 23. Part of that is the fault itself, which restarts banking twice. The rest is the
mechanism, which is not the one the hypothesis assumed. A clock ahead does not refuse every token: it makes each
one look 120 s older. With a 300 s lifetime and 30 s of tolerance, banking refuses only tokens in their last 90 s,
and logistics then fetches a new one. Every payment settled once the clock was right, and no capture or hold was
recorded at a wrong time.

**Verdict.** No money moved on a wrong time and every invariant held; the hypothesis's "refuses tokens" holds only
for tokens near their end. A clock behind would refuse new tokens as not yet valid. Clocks are kept by the host's
NTP: the containers share it.

## Measured

### Run 46565629806

Intel Xeon Platinum 8573C, 4 vCPUs, 15,982 MiB. Fault: banking-service's clock 120s ahead for 90 s (beyond its 30 s token tolerance), then restored, 123 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 36 ms | 1 s | none |
| During the fault | 123 of 123 | 65 ms | 1 s | none |
| After it | 15 of 15 | 34 ms | 1 s | none |

- Waiting for payment, peak: 1 in the steady state, 23 during the fault,
  21 after it.
- Recovered (five bookings in a row) 4 s after the fault was removed.
- Settled: 168 BOOKED, 0 unsettled.
- Auditor: every invariant holds.

### Run 46553004013

Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB. Fault: banking-service's clock 120s ahead for 90 s (beyond its 30 s token tolerance), then restored, 117 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 28 ms | not measured | none |
| During the fault | 117 of 117 | 43 ms | not measured | none |
| After it | 15 of 15 | 27 ms | not measured | none |

- Waiting for payment, peak: 1 in the steady state, 12 during the fault,
  0 after it.
- Recovered (five bookings in a row) 4 s after the fault was removed.
- Settled: 162 BOOKED, 0 unsettled.
- Auditor: every invariant holds.
