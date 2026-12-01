# Kafka killed under a burst

**Hypothesis.** Bookings keep being accepted with the broker gone; events wait in the outboxes and are published once it is back, in order per aggregate.

**Fault.** `docker compose kill -s SIGKILL kafka` for 30 s while the same customer books a burst of 40 at 4 a second
beside the steady one, then `up -d --wait`.

**What happened.** No booking failed because of the broker. Events are written to each service's outbox in the
booking's transaction (ADR 0025), so a booking never waits for Kafka; the relays published the backlog once the
broker was back. In one run 7 bookings were refused with 429: the burst and the steady customer together are 5 a
second against a booking budget of 2 a second with a burst of 10 (ADR 0017). That is the limiter's answer whether
the broker is up or not. Waiting for payment stayed at 1 to 3: payments go over HTTP, not Kafka.

**Verdict.** The hypothesis held. The auditor read every topic back: per aggregate, every event in order, no gap and
no event published twice.

## Measured

### Run 46565629806

Intel Xeon Platinum 8573C, 4 vCPUs, 15,982 MiB. Fault: kafka killed (SIGKILL) for 30 s during a burst of 40 bookings, then started, 51 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 83 ms | 1 s | none |
| During the fault | 52 of 52 | 126 ms | 1 s | none |
| After it | 15 of 15 | 66 ms | 1 s | none |

- Waiting for payment, peak: 1 in the steady state, 1 during the fault,
  1 after it.
- Recovered (five bookings in a row) 5 s after the fault was removed.
- Settled: 97 BOOKED, 0 unsettled.
- Auditor: every invariant holds.

### Run 46553004013

Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB. Fault: kafka killed (SIGKILL) for 30 s during a burst of 40 bookings, then started, 46 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 71 ms | not measured | none |
| During the fault | 39 of 46 | 80 ms | not measured | 429 Too Many Requests: 7 |
| After it | 15 of 15 | 51 ms | not measured | none |

- Waiting for payment, peak: 0 in the steady state, 3 during the fault,
  1 after it.
- Recovered (five bookings in a row) 4 s after the fault was removed.
- Settled: 84 BOOKED, 0 unsettled.
- Auditor: every invariant holds.
