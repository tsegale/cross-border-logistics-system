# Keycloak down past the token lifetime

**Hypothesis.** Without Keycloak no new token can be had: requests fail with 401 once tokens expire, nothing half-done remains, and everything resumes when it is back.

**Fault.** `docker compose stop keycloak` for 420 s, longer than the 300 s access token lifetime, then
`up -d --wait`.

**What happened.** Tokens already issued kept working: the services validate them against keys they cached
(ADR 0017), so the customer booked for as long as its token lived. Once it expired, its next attempt waited on a
login that Keycloak, stopped, could not give, and completed only once Keycloak was back. How long no booking
completed is the outage less what was left of the token, plus Keycloak's start:

- run 46576722151 (AMD EPYC 9V45, 4 vCPUs, 15,983 MiB): 209 bookings in the first 208 s of the fault, then one
  attempt that took 223 s and completed 12 s after Keycloak was started again; 221 s without a booking;
- run 46565629806: the token expired 21 s into the fault; 414 s without a booking.

A login refused while Keycloak is stopping or starting is counted as `SystemExit` in the tables: the chaos client's
token helper exits when Keycloak refuses. The after-the-fault p95 is the attempt that waited on the login.

Counted per attempt both look clean (every attempt succeeded in the rerun) because a client waiting on a login is
one attempt however long it waits: the reason each window now records its longest stretch without a booking, and
every attempt with its time. The payment path was barely exercised: nothing new waited for payment (the peak stayed
at 1). Logistics' own token for banking also lives 300 s (client credentials), so an outage this long could stop
payments too; not measured here, and those payments would wait in the outbox and settle once Keycloak is back, as
partition-banking shows for a lost path.

**Verdict.** The hypothesis held for everything already in flight: nothing half-done, every booking settled, every
invariant held. Keycloak is a single point of failure for new logins, and an outage longer than a token's lifetime
is an outage for customers.

## Measured

### Run 46576722151

AMD EPYC 9V45, 4 vCPUs, 15,983 MiB. Fault: Keycloak stopped for 420 s, past the 300 s access token lifetime, 429 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 96 ms | 1 s | none |
| During the fault | 209 of 209 | 56 ms | 221 s | none |
| After it | 19 of 19 | 222,953 ms | 3 s | none |

- Waiting for payment, peak: 1 in the steady state, 1 during the fault,
  0 after it.
- Recovered (five bookings in a row) 6 s after the fault was removed.
- Settled: 258 BOOKED, 0 unsettled.
- Auditor: every invariant holds.

### Run 46565629806

Intel Xeon Platinum 8573C, 4 vCPUs, 15,982 MiB. Fault: Keycloak stopped for 420 s, past the 300 s access token lifetime, 435 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 57 ms | 1 s | none |
| During the fault | 22 of 24 | 39 ms | 414 s | 503 Service Unavailable: 1, SystemExit: 1 |
| After it | 16 of 16 | 109,560 ms | 1 s | none |

- Waiting for payment, peak: 1 in the steady state, 1 during the fault,
  1 after it.
- Recovered (five bookings in a row) 4 s after the fault was removed.
- Settled: 68 BOOKED, 0 unsettled.
- Auditor: every invariant holds.

### Run 46553004013

Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB. Fault: Keycloak stopped for 420 s, past the 300 s access token lifetime, 429 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 30 ms | not measured | none |
| During the fault | 43 of 45 | 30 ms | not measured | 503 Service Unavailable: 1, SystemExit: 1 |
| After it | 16 of 16 | 83,473 ms | not measured | none |

- Waiting for payment, peak: 1 in the steady state, 1 during the fault,
  1 after it.
- Recovered (five bookings in a row) 4 s after the fault was removed.
- Settled: 89 BOOKED, 0 unsettled.
- Auditor: every invariant holds.
