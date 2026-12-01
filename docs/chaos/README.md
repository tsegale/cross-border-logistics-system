# Chaos experiments

Eight faults, each injected the way it happens in production, each ending with the invariant auditor (ADR 0044).
The method is ADR 0045's; the runner is `scripts/chaos.py`, run by `.github/workflows/resilience.yml` on a
GitHub-hosted runner of its own.

    docker compose -f docker-compose.yml -f infra/chaos/compose.chaos.yml up -d --wait
    python scripts/chaos.py all --out chaos          # or one experiment by name

## How each experiment runs

1. The hypothesis is stated before the fault and printed with the result.
2. **Steady state:** a customer books a shipment every second through the gateway for 30 s, and keeps booking until
   the experiment ends.
3. **The fault** is applied, held, and removed.
4. **Recorded**, per window (steady state, during the fault, after it):
   - attempts, successes and their p95, and each failure by its reason;
   - the longest stretch with no booking completed. A customer blocked on one request counts as one attempt however
     long it waits, so the success rate alone can hide an outage;
   - the peak number of shipments waiting for payment, read from logistics' database every 5 s. Bookings are accepted
     before banking is asked, so a fault on the payment path shows here and not in the customer's success rate.
5. **Recovery** is the time from removing the fault until five bookings in a row succeed.
6. **Settled:** every booking the customer made must reach `BOOKED` within 7 minutes.
7. **The auditor** (`scripts/audit_invariants.py`) checks both services' invariants, the captures of each against
   the other's, and every event on every topic. An experiment passes only if every booking settled and every
   invariant holds.

Toxiproxy sits in two paths only, logistics to banking and banking to its database
(`infra/chaos/compose.chaos.yml`). Each path is named through one container's hosts file, so TLS still verifies the
real names (ADR 0040).

## Results

Runs 46565629806 (Intel Xeon Platinum 8573C) and 46553004013 (Intel Xeon 6975P-C), and for keycloak-down also
46576722151 (AMD EPYC 9V45), each on a GitHub-hosted runner with 4 vCPUs and about 15.7 GiB. Bookings are per run,
in that order; the other columns are the range over the runs. The longest stretch without a booking was first
recorded in 46565629806, so the older run has none.

| Experiment | Bookings during the fault | Longest without a booking, s | Waiting for payment, peak during the fault | Recovered after, s | Settled, invariants hold |
| --- | --- | ---: | ---: | ---: | --- |
| [kill-banking](kill-banking.md) | 50 of 50, 43 of 43 | 1 | 43 to 50 | 4 to 5 | yes |
| [kill-kafka](kill-kafka.md) | 52 of 52, 39 of 46 | 1 | 1 to 3 | 4 to 5 | yes |
| [partition-banking](partition-banking.md) | 61 of 61, 61 of 61 | 1 | 58 | 5 | yes |
| [slow-banking-db](slow-banking-db.md) | 61 of 61, 61 of 61 | 1 | 58 | 5 | yes |
| [keycloak-down](keycloak-down.md) | 209 of 209, 22 of 24, 43 of 45 | 221 to 414 | 1 | 4 to 6 | yes |
| [redis-down](redis-down.md) | 3 of 66, 3 of 66 | 64 | 0 | 4 | yes |
| [clock-skew](clock-skew.md) | 123 of 123, 117 of 117 | 1 | 12 to 23 | 4 | yes |
| [certificate-expiry](certificate-expiry.md) | 459 of 459, 458 of 458 | 1 | 1 | 4 to 5 | yes |

Every experiment passed: every booking settled and every invariant held. Three left the customer without bookings
for a while, each by a choice recorded on its page:
- **keycloak-down:** a customer whose token expires cannot log in again until Keycloak is back;
- **redis-down:** the rate limiter fails closed (ADR 0017), so a Redis outage is a booking outage;
- **certificate-expiry:** pooled connections keep working and new ones are refused, so callers fail unevenly.
