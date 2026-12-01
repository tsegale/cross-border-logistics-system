# Banking's database slow

**Hypothesis.** A slow banking database slows payments but loses none, and bookings at the edge are not refused for it.

**Fault.** Toxiproxy adds 300 ms to every packet between banking and its database for 60 s.

**What happened.** Customers were not refused: bookings do not touch banking's database. Payments slowed down
enough to queue: shipments waiting for payment rose to 58 in both runs, then drained to 0 or 1 within the
after-fault window once the latency was removed. None was lost, and none was paid twice.

**Verdict.** The hypothesis held.

## Measured

### Run 46565629806

Intel Xeon Platinum 8573C, 4 vCPUs, 15,982 MiB. Fault: 300 ms added to every packet between banking and its database for 60 s, 60 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 52 ms | 1 s | none |
| During the fault | 61 of 61 | 44 ms | 1 s | none |
| After it | 15 of 15 | 92 ms | 1 s | none |

- Waiting for payment, peak: 1 in the steady state, 58 during the fault,
  1 after it.
- Recovered (five bookings in a row) 5 s after the fault was removed.
- Settled: 106 BOOKED, 0 unsettled.
- Auditor: every invariant holds.

### Run 46553004013

Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB. Fault: 300 ms added to every packet between banking and its database for 60 s, 60 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 30 ms | not measured | none |
| During the fault | 61 of 61 | 31 ms | not measured | none |
| After it | 15 of 15 | 34 ms | not measured | none |

- Waiting for payment, peak: 1 in the steady state, 58 during the fault,
  0 after it.
- Recovered (five bookings in a row) 5 s after the fault was removed.
- Settled: 106 BOOKED, 0 unsettled.
- Auditor: every invariant holds.
