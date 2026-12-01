# Logistics cut off from banking

**Hypothesis.** With logistics cut off from banking, bookings are accepted and wait for payment; after the partition every one is paid once.

**Fault.** Toxiproxy disables the logistics-to-banking path for 60 s (`toggle`): open connections are closed and
new ones refused. Banking stays up for the gateway and everyone else.

**What happened.** The customer saw nothing: 61 of 61 bookings succeeded in both runs. Shipments waiting for payment
rose to 58, one per second of the partition, and peaked at 63 just after it, while the relay's backoff came round
again. Every one was then paid once.

**Verdict.** The hypothesis held. Every booking settled as booked, with one hold each.

## Measured

### Run 46565629806

Intel Xeon Platinum 8573C, 4 vCPUs, 15,982 MiB. Fault: logistics cut off from banking for 60 s (Toxiproxy), banking up for everyone else, 60 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 50 ms | 1 s | none |
| During the fault | 61 of 61 | 46 ms | 1 s | none |
| After it | 15 of 15 | 178 ms | 1 s | none |

- Waiting for payment, peak: 1 in the steady state, 58 during the fault,
  63 after it.
- Recovered (five bookings in a row) 5 s after the fault was removed.
- Settled: 106 BOOKED, 0 unsettled.
- Auditor: every invariant holds.

### Run 46553004013

Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB. Fault: logistics cut off from banking for 60 s (Toxiproxy), banking up for everyone else, 60 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 47 ms | not measured | none |
| During the fault | 61 of 61 | 34 ms | not measured | none |
| After it | 15 of 15 | 142 ms | not measured | none |

- Waiting for payment, peak: 1 in the steady state, 58 during the fault,
  63 after it.
- Recovered (five bookings in a row) 5 s after the fault was removed.
- Settled: 106 BOOKED, 0 unsettled.
- Auditor: every invariant holds.
