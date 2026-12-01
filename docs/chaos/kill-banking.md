# Banking killed

**Hypothesis.** Bookings keep being accepted while banking is gone; their holds are made once banking is back, none twice, and the ledger reconciles.

**Fault.** `docker compose kill -s SIGKILL banking-service`, 30 s, then `up -d --wait`: no shutdown hook, no
draining, connections cut mid-request.

**What happened.** The customer did not notice: every booking during the fault succeeded, because logistics accepts
a booking before it asks banking for the hold (ADR 0012). The cost was on the payment path. Shipments waiting for
payment rose to 43 and 50, about one per second of the outage, and in the slower run kept rising to 55 while banking
started. The payment relay retried with the same `Idempotency-Key` per command, so when banking was back each
shipment got exactly one hold.

**Verdict.** The hypothesis held. Every booking was booked, none twice, and the ledger reconciled.

## Measured

### Run 46565629806

Intel Xeon Platinum 8573C, 4 vCPUs, 15,982 MiB. Fault: banking-service killed (SIGKILL) for 30 s, then started, 49 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 247 ms | 1 s | none |
| During the fault | 50 of 50 | 141 ms | 1 s | none |
| After it | 15 of 15 | 522 ms | 1 s | none |

- Waiting for payment, peak: 1 in the steady state, 50 during the fault,
  55 after it.
- Recovered (five bookings in a row) 5 s after the fault was removed.
- Settled: 95 BOOKED, 0 unsettled.
- Auditor: every invariant holds.

### Run 46553004013

Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB. Fault: banking-service killed (SIGKILL) for 30 s, then started, 43 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 76 ms | not measured | none |
| During the fault | 43 of 43 | 78 ms | not measured | none |
| After it | 15 of 15 | 121 ms | not measured | none |

- Waiting for payment, peak: 1 in the steady state, 43 during the fault,
  0 after it.
- Recovered (five bookings in a row) 4 s after the fault was removed.
- Settled: 88 BOOKED, 0 unsettled.
- Auditor: every invariant holds.
