# 45. Load, soak and chaos: measured on hosted runners, each ending with the auditor

Date: 2026-12-01 · Status: Accepted · Builds on ADR 0029 (memory budgets), ADR 0044 (invariant auditor), ADR 0046
(point-in-time recovery)

## Context
Earlier benchmarks answered narrow questions: one locking strategy against another, one relay against another
(docs/benchmarks). Nothing said how much load the whole stack takes before it stops keeping up, what hours of steady
traffic do to it, or what a failed dependency costs. The Phase 7 brief asks for:
- the knee, with k6;
- a soak of at least 2 hours;
- eight chaos experiments, each ending with the invariant auditor;
- a measured restore drill (ADR 0046).

A laptop running other work gives numbers nobody can repeat. Its Docker VM also has 3.7 GiB, less than the stack's
limits add up to.

## Decision
- **Each suite runs on a GitHub-hosted runner of its own** (`.github/workflows/resilience.yml`, started by hand, never
  on push): the knee, the soak, the chaos experiments and the restore drill run in parallel on four runners, so none
  shares a machine with another. Every result names the runner's CPU, vCPUs and memory.
- **The knee is an open model.** k6 offers bookings (quote, then `POST /api/v1/shipments`) at a constant arrival rate,
  2 minutes per rate, after a discarded minute at 4/s. The rate doubles from 8/s, then steps 96, 128, 192, 256, 384
  and 512/s. A rate keeps up when:
  - p95 of the booking stays within the 500 ms booking-latency SLO (docs/slo.md);
  - at most 0.5 % of bookings fail;
  - k6 dropped no iterations, so the rate was in fact offered;
  - payment kept pace: when the rate ends, at most five seconds of its bookings are still waiting for payment.
    A booking is accepted before banking is asked, so the gateway alone can keep up with a rate that payment
    cannot. The stack drains (`benchmarks/drain.py`) before the next rate, which starts from an empty backlog.

  Two rates in a row that do not keep up end the run; the knee is the last rate that kept up. Payers are 32 funded
  accounts used in turn, so one payer's row lock is not what is measured. The booking budget is raised for the run
  (`benchmarks/compose.bench.yml`); the rate limiter is ADR 0017's question, not this one's.
- **The soak is 2 hours at 5 bookings a second** (`benchmarks/soak.py`), a rate the knee shows is far below capacity,
  so what changes over time is the system, not the load. Per 10-minute window: offered, failed, p50, p95 and p99.
  Every minute, each container's memory, so a leak is a slope. Throughout, `memory_peaks.py` records resident memory
  and each JVM's heap, non-heap, threads and GC (ADR 0029). At the end, every booking must have settled.
- **A chaos experiment** (`scripts/chaos.py`, docs/chaos) has the same shape every time:
  1. state a hypothesis before the fault;
  2. measure the steady state: a customer booking every second through the gateway, for 30 s;
  3. apply one fault, then remove it;
  4. record:
     - what the fault cost the customer;
     - how long until five bookings in a row succeed;
     - the peak number of bookings waiting for payment before, during and after the fault, read from logistics'
       database. A booking is accepted before banking is asked, so the customer's success rate cannot show a fault
       on the payment path, and this can;
  5. wait until every accepted booking has settled;
  6. run the invariant auditor, `scripts/audit_invariants.py`.

  The auditor checks both services' invariants, the capture totals of each against the other's, and every event on
  every topic. An experiment passes only if every booking settled and every invariant holds.
- **Faults are injected the way they happen**: SIGKILL, `docker compose stop`, Toxiproxy (TCP latency and cut
  connections), a clock offset, a short-lived certificate with the CA stopped. Toxiproxy sits in two paths only
  (logistics to banking, banking to its database), named through one container's hosts file, so TLS still checks
  the real names (ADR 0040).
- **The restore drill** (`scripts/restore_drill.py`) is part of the same workflow, on a runner of its own (ADR 0046).

## Consequences
- **The numbers are a hosted runner's, not production's.** 4 vCPUs share every container, the load generator
  included. The knee is this stack on that machine, and a different runner model gives a different knee; the runner
  is named with every result. The docs give ranges where runs differ, never a single number from one run.
- **A full run takes about 2.5 hours** of wall time, most of it the soak. It is not run on push; it is run before a
  release and after any change to the limits, the pools or the payment path.
- **What the runs found is fixed in the code, with its own commit and ADR line**:
  - the gateway kept a moved service's old address for up to 600 s (`UpstreamDns`);
  - the JVMs kept a failed DNS lookup 10 s, so banking did not see its database come back;
  - the heap's maximum, measured non-heap and native memory exceeded three JVMs' limits, and the gateway was
    OOM-killed under ZAP (ADR 0029);
  - the memory alert counted page cache (runbook container-memory.md);
  - Postgres's default shared buffers could fill its container;
  - the auditor read each topic until it was idle, which a stack still publishing a backlog never is: it now reads to
    the offsets at its start, and the knee waits for the backlog to drain (`benchmarks/drain.py`) and records how
    long that took;
  - CI's ZAP scan met the money routes' rate limit, and its SQL injection rule read a 429 against a 400 as a
    manipulated query: the scan now runs past the limits;
  - the restore drill's RPO counted idle time before the last batch; it is now the age, at the crash, of the oldest
    commit lost;
  - the payment relay sent one batch of 20 per 500 ms run, so bookings were paid at 40 a second at most, while the
    gateway accepted them five times faster: the knee left 87,265 bookings waiting for payment. It now runs rounds
    while each claims a full batch and banking answers, as the event relay does, and the knee drains its backlog
    before the auditor;
  - after a point-in-time restore the only backup was on the old timeline, so a crash soon after brought back the
    holds the restore had rolled back: a database now takes a full backup when its timeline changes (ADR 0046).
- **What the runs found and left as it is**, each on its experiment's page:
  - a customer whose token expires while Keycloak is down cannot book until it is back (keycloak-down);
  - a Redis outage is a booking outage, by ADR 0017's choice to fail closed (redis-down);
  - an expired certificate breaks only new connections, so callers fail unevenly; the 6 h alert is the signal
    (certificate-expiry).
- **A success rate counts attempts, not time.** A customer blocked on one request is one attempt however long it
  waits, so every chaos window also records its longest stretch without a booking.
- **The results** are in docs/benchmarks/knee.md, soak.md and restore.md, and in docs/chaos.
