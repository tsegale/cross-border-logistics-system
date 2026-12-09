# 67. Section 5 from a session runner: faults from the owner's machine, load from inside the cluster

Date: 2026-12-09 · Status: Accepted · Phase 8, section 5 · Builds on ADRs 0045, 0060, 0066

## Context
Section 5 reruns Phase 7's chaos method against staging. Staging exists only in paid, same-day sessions (ADR 0066), so
every hour spent writing or fixing code during one is billed, and the owner has deferred both sessions to one week
before applying for roles. Phase 7's runner (`scripts/chaos.py`) drives Docker Compose only. On staging:

- the databases are RDS in private subnets, Kafka is Strimzi inside the cluster, and the only way in from outside is
  the public edge, behind WAF;
- WAF's rate rule blocks one address past 6,000 requests in 5 minutes (20 a second), far below the system's knee on
  the laptop;
- one customer's bookings are limited by the gateway to 2 a second (`RATE_LIMIT_BOOKING_RPS`), which load from one
  generator exceeds;
- Argo CD's self-heal puts back anything an experiment changes, and the root application puts back the other
  applications' specs;
- AWS Backup takes no continuous backup on demand, and its plan's continuous rule first runs at 01:00 UTC, after the
  session ([AWS Backup, continuous backups](https://docs.aws.amazon.com/aws-backup/latest/devguide/point-in-time-recovery.html),
  checked 2026-12-09).

## Decision
- **One runner per session** (`scripts/cloud_session.py`), from the owner's machine with the owner's credentials: the
  bring-up and teardown workflows, the backups, each experiment and the knee, in the order written down beforehand. It
  stops only when an invariant audit fails, and resumes at a step.
- **Every command through one place** (`scripts/cloud_ops.py`) with a dry run that prints each command and calls
  nothing, not even a read: reads return a sample, so the dry run takes the code paths staging would take. Every
  experiment and both sessions run as dry runs in CI, and the faults that exist on kind (pods, nodes, KEDA, rollouts,
  the knee's Job) run there for real on every pull request.
- **The steady state through the edge, load from inside.** The customer's one booking a second goes through WAF and
  the load balancer, as on staging's smoke test. The knee and the rollouts' load run as k6 Jobs against the gateway's
  Service, with network policies of their own that the runner removes. A Job's tokens live 5 minutes, so a rate
  lasts at most 4, and an experiment's load is a chain of 3-minute Jobs started every 150 s (twice the rate where
  two overlap, recorded with the result).
- **Reaching the data**: RDS as each database's owner from a console pod that reuses the bootstrap Job's image,
  network policy and secret; Kafka in a broker pod as a new read-only `auditor` KafkaUser (topics `freightflow.*`,
  groups `audit-*`), so the auditor checks every topic's order on staging too.
- **During a session** the root application's automated sync is off, the gateway's application paused and its limits
  raised (500 a second), and each experiment pauses the one application it changes. The teardown ends the session
  either way.
- **The restore drill** restores banking with RDS's own point-in-time recovery to a new Multi-AZ instance, repairs it
  with `scripts/after_restore.py`, and points banking at it through a Helm parameter on its Argo CD application.
  Banking stays there for the rest of the session: going back would lose what it wrote since. The teardown deletes
  the restored instance, and a zone experiment's network ACL if one was left, before `tofu destroy`.
- **A zone's loss is scripted** (cordon, a deny-all network ACL on its private subnets, the failovers of whatever has
  its primary there, all at once), not AWS Fault Injection Service, whose actions are billed per action-minute.

## Consequences
- A session needs no new code; what is unproven is only what kind cannot have (RDS, ElastiCache, a zone's network),
  whose commands the dry run shows and a reviewer can check against AWS's CLI reference.
- The knee on EKS measures the system from the gateway inward; the edge's own capacity is not measured.
- The raised limits and the paused applications make staging differ from git during a session. That is why the
  session ends in a teardown, and why no experiment's result is read as the gateway's limiting behaviour.
- The owner's machine must stay connected for the session; a dropped connection is resumed with `--from`.
