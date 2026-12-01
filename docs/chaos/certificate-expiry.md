# Banking's certificate expires

**Hypothesis.** An expired certificate is refused by every caller, the alert fires, and renewal after the CA returns restores the service.

**Fault.** The agent issues banking-service a 6-minute certificate (step-ca's minimum is 5), the CA is stopped so it
cannot be renewed, and after 450 s, past the expiry, the CA is started and every certificate renewed.

**What happened.** A new connection to banking after the expiry was refused: curl from logistics' container, with
logistics' own certificate, could not verify banking's. Payments kept flowing anyway: shipments waiting for payment
stayed at 1, and every booking was paid. TLS checks a certificate when a connection is opened. Logistics pays a
booking every second over pooled connections opened before the expiry, and banking's 20 s keep-alive never expired
them, so no new handshake was needed until the renewal.

**Verdict.** Half the hypothesis held: every new connection refuses the expired certificate, and renewal restores
the service. Connections already open outlive it, so an expired certificate breaks callers unevenly, whenever a
pool opens a new connection. `CertificateNotRenewed` pages 6 h before an expiry (docs/slo.md), and that page,
not the failures, is the signal to act on.

## Measured

### Run 46565629806

Intel Xeon Platinum 8573C, 4 vCPUs, 15,982 MiB. Fault: banking-service given a 6m certificate, the CA stopped until it had expired, then started, 459 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 40 ms | 1 s | none |
| During the fault | 459 of 459 | 36 ms | 1 s | none |
| After it | 15 of 15 | 42 ms | 1 s | none |

- Waiting for payment, peak: 1 in the steady state, 1 during the fault,
  0 after it.
- Recovered (five bookings in a row) 4 s after the fault was removed.
- Settled: 504 BOOKED, 0 unsettled.
- Auditor: every invariant holds.

### Run 46553004013

Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB. Fault: banking-service given a 6m certificate, the CA stopped until it had expired, then started, 458 s in all.

| Window | Bookings succeeded | p95 of the successes | Longest without a booking | Failures |
| --- | --- | ---: | ---: | --- |
| Steady state | 30 of 30 | 32 ms | not measured | none |
| During the fault | 458 of 458 | 27 ms | not measured | none |
| After it | 15 of 15 | 28 ms | not measured | none |

- Waiting for payment, peak: 1 in the steady state, 1 during the fault,
  1 after it.
- Recovered (five bookings in a row) 5 s after the fault was removed.
- Settled: 503 BOOKED, 0 unsettled.
- Auditor: every invariant holds.
