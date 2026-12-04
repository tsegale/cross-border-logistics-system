# 63. Scaling: CPU for the HTTP services, Kafka lag for the consumer

Date: 2026-12-03 · Status: Accepted · Phase 8, section 2

## Context
The gateway, banking and logistics serve HTTP; their load shows as CPU. notification-service is a Kafka consumer: its
work is the events waiting in its group, and its CPU stays low while the backlog grows (it waits on SMTP). An HPA on
CPU would not add a consumer when one is needed.

## Sources, checked 2026-12-03
- KEDA 2.21.1 (2026-11-15), chart `keda` 2.21.1 from `https://kedacore.github.io/charts`.
- KEDA documentation, Apache Kafka scaler (2.21): `lagThreshold` is the target lag per replica; without
  `allowIdleConsumers` replicas never exceed the topic's partitions; `sasl: scram_sha512`, `tls: enable` and `ca`
  from a TriggerAuthentication.
- The topics notification-service reads, `freightflow.hold.v1` and `freightflow.shipment.v1`, have six partitions each
  (`EventTopics` in banking and logistics).

## Decision
- **HTTP services: an HPA on CPU** (70 %), two to six replicas, as the charts already have.
- **notification-service: KEDA on consumer lag**, one Kafka trigger per topic its group reads, two to six replicas
  (two for the zones, six for the partitions), one replica per 50 events waiting, scaled down after five quiet
  minutes. KEDA reads the lag as notification's own Kafka user (Describe on its group and topics already granted,
  ADR 0022) over SCRAM and TLS verified against the internal root; Kafka's listener admits KEDA's operator by
  namespace and label, nothing more.
- **Whoever scales owns the count**: the Deployment leaves `replicas` out when an HPA or KEDA manages it, so Argo CD's
  self-heal never fights the autoscaler.
- **Tested on kind in CI** (`deploy/kind/keda-test.sh`): the ScaledObject must turn Ready and the external metrics
  API must answer with a lag for each topic, which needs the password, the CA and the ACLs all right.

## Consequences
- A scale-up under a real backlog is shown in section 5's load runs on staging, not on kind, where the consumer
  drains a burst faster than KEDA's 15 s polling.
- The outbox relays (banking, logistics) scale with their services' HPAs; that several relays stay correct together
  rests on their lease-based claims (ADR 0025), shown under load in section 5.

## The connection budget (2026-12-04)
A pool is per pod, so every ceiling an autoscaler allows is also a demand on the database. The first rollout test on
kind (two replicas of banking, logistics and notification, each rolled under 4 bookings a second) failed 551 of 960
bookings: two replicas of a 32-connection pool and the rollout's third pod filled PostgreSQL's 97 slots ("remaining
connection slots are reserved"), new pods timed out acquiring connections after 2 s, and logistics' database
restarted. Staging had the same fault at its own scale: six replicas and a surge of 32 would need 224 connections,
over db.t4g.small's default `max_connections` (`LEAST(DBInstanceClassMemory/9531392, 5000)`, under 225).

- **Pools are sized per environment** (`<DATABASE>_DB_MAX_POOL_SIZE`): 16 for banking and logistics, 8 for
  notification, on kind and staging; compose keeps 32 for its single container.
- **Checked before any sync**: `scripts/connection_budget.py`, run by `deploy/check-environment.sh`, fails a render
  whose `(maximum replicas + 1 surge) x pool + 2` (the migrate Job) exceeds the environment's
  `connections.yaml` (staging: 200 per database, leaving room under 225 for the master user, the bootstrap Job and
  an operator). Staging at its ceilings: banking 114, logistics 114, notification 58.
- **Measured on kind after the change** (GitHub's ubuntu-24.04 runner, 4 vCPUs, 16 GB): 961 bookings at 4 a second for
  four minutes while logistics, banking and notification were rolled in turn, two replicas each; none failed, both
  outboxes and the payment backlog drained, and both services' invariant audits held.
