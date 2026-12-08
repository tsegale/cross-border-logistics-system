# Section 5 on staging: the sessions, planned before the first one

Staging runs only in time-boxed sessions, built and torn down the same day, within 100 USD in total for section 5
(ADR 0066). Every hour of full staging costs about 1.68 USD whether it runs an experiment or waits for one
(docs/benchmarks/cloud-cost.md), so the order below is fixed before the first session, and each experiment starts as
soon as the previous one's auditor has passed.

The times are allotted boxes, not measurements; what each experiment measured goes in its own report in docs/chaos/.

## The method, as on the laptop

Phase 7's method (docs/chaos/README.md, ADR 0045), each experiment with its hypothesis written before the fault, the
steady state, the result and the invariant auditor's verdict:

- **Steady state**: a customer books a shipment every second through the public edge
  (`https://api.staging.freightflow.mrparata.codes`, through WAF and the ALB, well under WAF's 6,000 requests per 5
  minutes per address) for 60 s before the fault, and keeps booking until the experiment ends.
- **Recorded** per window (steady state, during the fault, after it): attempts, successes and p95, failures by reason,
  the longest stretch with no booking completed, and the peak of shipments waiting for payment.
- **Recovery**: from the fault's end until five bookings in a row succeed. **Settled**: every booking reaches `BOOKED`
  within 7 minutes. **The auditor** (`scripts/audit_invariants.py`, `FREIGHTFLOW_TARGET=remote`) must pass.
- An experiment that fails is recorded as failed, with what was seen; the session moves on to the next one, and the
  rerun goes in session 2's slack. No experiment is repeated in the same session to make its numbers look better.

## Ready before session 1 (nothing billed)

So that no session hour is spent writing code:

1. **The cloud runner**: `scripts/chaos.py` drives compose; a `--target staging` mode drives the same steady state and
   reports against staging, with each fault below as a named experiment using kubectl and the AWS CLI. Each
   experiment has a dry run that prints what it would do, checked on kind in CI where the fault exists there
   (pod and node faults; the AWS faults print only).
2. **The knee in the cluster**: the knee's k6 script as a Kubernetes Job against the gateway's Service, because above
   20 requests a second from one address WAF's rate rule would block the load generator before the system's knee.
3. **The session runner**: `scripts/cloud_session.py session-1` (and `session-2`) runs the list below in order and
   stops only when an auditor fails, so nothing waits on a person between experiments.
4. **The region-loss runbook** (docs/runbooks/region-loss.md): what is in eu-west-1 (the copy vault's daily snapshots,
   RDS's replicated automated backups), the RTO and RPO they give, and the steps to stand the system up there. Written
   and reviewed before any session; a full regional failover drill is optional and not planned.
5. The owner present for the bring-up's approval and reachable until the teardown's leftover check passes.

## Session 1: about 9 hours, from approval to the leftover check

| # | Box | What | Measures |
| ---: | ---: | --- | --- |
| 0 | up | **Staging up** (workflow), which ends with the smoke test and the audit | bring-up time, docs/benchmarks/cloud-up-down.md |
| 1 | 5 min | **On-demand backups**, started at once and left running: a continuous recovery point and a snapshot of each database with its copy to eu-west-1 | backup and copy times, checked at step 10 |
| 2 | 30 min | **KEDA scale-up**: notification-service's consumer paused, 600 events queued, then resumed | replicas over time, from 2 toward 6 at one per 50 events (ADR 0063); lag drained |
| 3 | 30 min | **A rollout under load**: logistics, banking and notification rolled in turn at 4 bookings a second | failed requests (the done-when: none) |
| 4 | 30 min | **A Keycloak pod lost**: one of the two instances deleted | refused bookings (the done-when: none) |
| 5 | 30 min | **The Valkey primary lost**: ElastiCache's test failover of the primary | refused bookings while the replica is promoted |
| 6 | 30 min | **A Kafka broker lost**: one broker's pod deleted, then its node | publication delay, events in order, nothing lost |
| 7 | 30 min | **A node drained during a rollout** | failed requests during both at once |
| 8 | 45 min | **RDS Multi-AZ failover under load**: banking's instance rebooted with failover, then logistics' | how long writes fail, what each service returns meanwhile, recovery |
| 9 | 60 min | **The knee on EKS**: the in-cluster k6 Job, stepped rates as on the laptop | the highest rate kept within the 500 ms SLO and paid as fast as it arrives |
| 10 | 5 min | Backups of step 1: each job and copy "Completed" | their durations |
| 11 | down | **Staging teardown** (workflow) | teardown time and leftovers, docs/benchmarks/cloud-up-down.md |

The knee runs last because it fills the cluster and leaves a backlog that would blur any experiment after it.

## Session 2: about 8 hours

| # | Box | What | Measures |
| ---: | ---: | --- | --- |
| 0 | up | **Staging up**: the second bring-up | bring-up time, second sample |
| 1 | 5 min | **On-demand backups**, as in session 1 | |
| 2 | 60 min | **RDS point-in-time restore** of banking to a new instance, to a time 10 minutes back; banking pointed at it, `scripts/after_restore.py`, the auditor; the restored instance deleted | time to restore, time until banking serves again, what was lost |
| 3 | 90 min | **One availability zone lost**: its nodes cordoned and drained, its subnets' network ACLs denying all traffic, and RDS and ElastiCache failed over where their primary is in that zone. Not AWS FIS, whose experiments are billed per action-minute: these faults are scripted and cost nothing extra | refused bookings, recovery, the auditor; Kafka keeps every topic writable (minimum in-sync replicas 2 of 3, ADR 0054) |
| 4 | 3 h | **Second samples**, in this order as time allows: experiments 4 to 8 of session 1, and any that failed there | a second run of each |
| 5 | 5 min | Backups of step 1 checked | |
| 6 | down | **Staging teardown** | teardown time, second sample |

## Time and money

- Each session's bring-up starts by 10:00 Windhoek time, so the 22:00 scheduled teardown never cuts an experiment;
  the teardown is started by hand when the list is done, and by 20:00 at the latest.
- At about 1.68 USD an hour, two sessions of at most 10 hours are about 34 USD; with the standing root, backups and
  data transfer, section 5 is planned at under 50 USD, leaving the rest of the 100 USD for a third session if one is
  needed. The budget's action stops further applies at 100 USD actually spent (ADR 0066).
- Cost Explorer's figure for each session's day is recorded in docs/benchmarks/cloud-cost.md the day after.
