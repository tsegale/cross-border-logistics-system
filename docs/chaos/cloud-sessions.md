# Section 5 on staging: the sessions, planned before the first one

**Status: the tooling is built and tested on kind; no session has run.** Both sessions run in one week, shortly
before the owner applies for roles, after the account checklist in docs/deployment.md ("The week of the sessions").
Until then every result below is pending, and nothing in AWS exists.

Staging runs only in time-boxed sessions, built and torn down the same day, within 100 USD in total for section 5
(ADR 0066). Every hour of full staging costs about 1.68 USD whether it runs an experiment or waits for one
(docs/benchmarks/cloud-cost.md), so the order below is fixed before the first session, and each experiment starts as
soon as the previous one's auditor has passed: `scripts/cloud_session.py` runs the list without a person between steps.

The times are allotted boxes, not measurements; what each experiment measured goes in its own report in docs/chaos/.

## The method, as on the laptop

Phase 7's method (docs/chaos/README.md, ADR 0045), each experiment with its hypothesis written before the fault, the
steady state, the result and the invariant auditor's verdict:

- **Steady state**: a customer books a shipment every second through the public edge
  (`https://api.staging.freightflow.mrparata.codes`, through WAF and the ALB, well under WAF's 6,000 requests per 5
  minutes per address) for 60 s before the fault, and keeps booking until the experiment ends.
- **Recorded** per window (steady state, during the fault, after it): attempts, successes and p95, failures by reason,
  the longest stretch with no booking completed, and the peak of shipments waiting for payment; and what the fault
  itself measured (a failover's duration, the replicas KEDA asked for, the in-cluster load's failed requests).
- **Recovery**: from the fault's end until five bookings in a row succeed. **Settled**: every booking reaches `BOOKED`
  within 7 minutes. **The auditor** (`scripts/audit_invariants.py`) must pass: the services' own audits and the capture
  totals through the edge, and every topic read in a broker pod as the read-only `auditor` KafkaUser.
- An experiment that fails is recorded as failed, with what was seen; the session moves on to the next one, and the
  rerun goes in session 2's slack (`--rerun`). No experiment is repeated in the same session to make its numbers look
  better. Only a failed audit stops a session: what came after it would measure a broken system.

## The tooling

Built so that no session hour is spent writing code, and tested on every pull request by CI's "Section 5's
experiments on kind, dry runs" job (deploy/kind/experiments-test.sh):

| Piece | What it does | Tested |
| --- | --- | --- |
| `scripts/chaos.py --target kind\|staging` | The laptop's steady state, recovery, settling and auditor around the faults of `scripts/chaos_cloud.py`; `--dry-run` prints every command in order and calls nothing | kind: keycloak-pod-lost, kafka-broker-lost, rollout-under-load, node-drained-during-rollout, keda-scale-up run for real; all nine as dry runs |
| `scripts/chaos_cloud.py` | The faults: kubectl for pods and nodes, the AWS CLI for ElastiCache, RDS and a zone's network ACL; each puts back what it changed in a `finally` | as above; the AWS faults (valkey-primary-lost, rds-failover, zone-lost, pitr-restore) as dry runs only, since kind has no AWS |
| `scripts/cloud_knee.py` | The knee's k6 script as a Kubernetes Job against the gateway's Service, one Job per rate, the summary read back from its log, the drain and `knee_report.py` as on the laptop | kind: one Job at 4 a second for 30 s; staging: dry run |
| `scripts/cloud_session.py session-1\|session-2` | The list below, in order: the bring-up and teardown workflows, the backups, every experiment, the knee; resumable (`--from`), optional steps skipped past `--stop-at` | both sessions as dry runs |
| `scripts/cluster.py` | Where the databases and brokers are on each target: on staging RDS as each database's owner from a console pod (the bootstrap Job's image, network policy and secret), Kafka in a broker pod as a KafkaUser | the auditor on kind reads every topic through it |
| `docs/runbooks/region-loss.md` | What is in eu-west-1, the RPO and RTO it gives, the steps to stand the system up there | written and reviewed; a regional drill is not planned |

How the session changes staging while it runs, and why:

- **The root application's automated sync is off** for the whole session. Its self-heal would put back every
  application's spec, including an experiment's pause of one application. Each application's own sync stays on except
  while an experiment holds it; the teardown removes everything either way.
- **The gateway's booking and money limits are raised** (`cloud_ops.GATEWAY_LIMITS`), its application paused for the
  session. One customer's bookings are limited to 2 a second, which is the gateway's protection and not what the
  experiments measure; the steady state's 1 a second would be within it, the load of the knee and the rollouts is not.
- **Load from inside the cluster** for the rollouts and the knee (4 bookings a second, and the knee's steps): from one
  address outside, WAF's rate rule would block the load generator at 20 requests a second. The edge is measured by the
  steady state, which books through it.

## Ready before session 1

1. The tooling above, green on main. Done.
2. The account checklist (docs/deployment.md, "The week of the sessions"), then deployment.md steps 1 and 2.
3. The owner present for the bring-up's approval and reachable until the teardown's leftover check passes.

## Session 1: about 9 hours, from approval to the leftover check

`python scripts/cloud_session.py session-1` (dry run: `--dry-run`).

| # | Box | What | Measures |
| ---: | ---: | --- | --- |
| 0 | up | **Staging up** (workflow), which ends with the smoke test and the audit | bring-up time, docs/benchmarks/cloud-up-down.md |
| 1 | 5 min | **On-demand snapshots** of each database, started at once and left running. AWS Backup takes no continuous backup on demand, and the plan's continuous rule first runs at 01:00 UTC, after the session ([AWS Backup, continuous backups](https://docs.aws.amazon.com/aws-backup/latest/devguide/point-in-time-recovery.html), checked 2026-12-09); point-in-time recovery comes from RDS's own automated backups | snapshot and copy times, checked at step 10 |
| 2 | 30 min | **KEDA scale-up**: notification-service's consumer paused, 600 events queued, then resumed | replicas over time, from 2 toward 6 at one per 50 events (ADR 0063); lag drained |
| 3 | 30 min | **A rollout under load**: logistics, banking and notification rolled in turn at 4 bookings a second | failed requests (the done-when: none) |
| 4 | 30 min | **A Keycloak pod lost**: one of the two instances killed | refused bookings and refused tokens (the done-when: none) |
| 5 | 30 min | **The Valkey primary lost**: ElastiCache's test failover of the primary | refused bookings while the replica is promoted |
| 6 | 30 min | **A Kafka broker lost**: one broker's pod killed, then its node drained | publication delay, events in order, nothing lost |
| 7 | 30 min | **A node drained during a rollout** | failed requests during both at once |
| 8 | 45 min | **RDS Multi-AZ failover under load**: banking's instance rebooted with failover, then logistics' | how long writes fail, what each service returns meanwhile, recovery |
| 9 | 60 min | **The knee on EKS**: the in-cluster k6 Job, stepped rates as on the laptop | the highest rate kept within the 500 ms SLO and paid as fast as it arrives |
| 10 | 15 min | Snapshots of step 1: each job "Completed", then copied to the locked vault in eu-west-1 | their durations |
| 11 | down | **Staging teardown** (workflow) | teardown time and leftovers, docs/benchmarks/cloud-up-down.md |

The knee runs last because it fills the cluster and leaves a backlog that would blur any experiment after it.

## Session 2: about 8 hours

`python scripts/cloud_session.py session-2 [--rerun <experiments that failed in session 1>]`.

| # | Box | What | Measures |
| ---: | ---: | --- | --- |
| 0 | up | **Staging up**: the second bring-up | bring-up time, second sample |
| 1 | 5 min | **On-demand snapshots**, as in session 1 | |
| 2 | 60 min | **RDS point-in-time restore** of banking to a new Multi-AZ instance, 10 minutes back, from RDS's automated backups; banking stopped, `scripts/after_restore.py` against the restored instance, banking pointed at it through its Argo CD application and started; the auditor. Banking stays on the restored instance for the rest of the session (going back would lose what it wrote since); the teardown deletes it | time to restore, time banking was stopped, what was lost (holds made again, captures to collect) |
| 3 | 90 min | **One availability zone lost**: its nodes cordoned, its private subnets' network ACL denying all traffic, and every Multi-AZ RDS instance and ElastiCache failed over where their primary is in that zone, all at once; held 15 minutes, then put back. Not AWS FIS, whose experiments are billed per action-minute: these faults are scripted and cost nothing extra | refused bookings, recovery, the auditor; Kafka keeps every topic writable (minimum in-sync replicas 2 of 3, ADR 0054) |
| 4 | 3 h | **Second samples**, in this order as time allows (skipped past `--stop-at`, 19:00): experiments 4 to 8 of session 1, and any that failed there | a second run of each |
| 5 | 15 min | Snapshots of step 1 checked and copied | |
| 6 | down | **Staging teardown** | teardown time, second sample |

## Time and money

- Each session's bring-up starts by 10:00 Windhoek time, so the 22:00 scheduled teardown never cuts an experiment;
  the session runner starts the teardown when the list is done, and skips the optional steps after 19:00 so it starts
  by 20:00 at the latest.
- At about 1.68 USD an hour, two sessions of at most 10 hours are about 34 USD; with the standing root, backups and
  data transfer, section 5 is planned at under 50 USD, leaving the rest of the 100 USD for a third session if one is
  needed. The budget's action stops further applies at 100 USD actually spent (ADR 0066).
- Cost Explorer's figure for each session's day is recorded in docs/benchmarks/cloud-cost.md the day after.
