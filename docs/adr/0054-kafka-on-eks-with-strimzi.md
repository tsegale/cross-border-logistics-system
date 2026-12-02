# 54. Kafka on EKS with Strimzi, not Amazon MSK

Date: 2026-12-03 · Status: Accepted · Phase 8, section 1 · Keeps ADRs 0003 (KRaft), 0022 (SCRAM and ACLs)

## Context
On the laptop Kafka 4.3.1 runs in KRaft mode with a SCRAM-SHA-512 user per service and ACLs from
`infra/kafka/acls.conf` (owner writes, consumers read as their own group, `*` a prefix for retry topics); topics are
declared by their owner (`EventTopics`), never auto-created. In the cloud it needs three brokers in three zones.

## Sources, checked 2026-12-03
- AWS Price List API, eu-central-1: MSK provisioned brokers per hour kafka.t3.small 0.0526, kafka.m7g.large 0.2445,
  kafka.m5.large 0.252, Express m7g.large 0.489; broker storage 0.119 per GB-month.
- Strimzi 1.3.1 release notes (GitHub, 2026-11-04): Kafka 4.2.x and 4.3.x (4.3.1 among them), Kubernetes 1.32 or
  newer, CRD API `v1` only.
- The laptop's broker: `apache/kafka:4.3.1`, SCRAM-SHA-512 (`infra/kafka/init.sh`).

## Options, per month for three brokers in three zones
| | MSK, kafka.m7g.large | MSK, kafka.t3.small | Strimzi on EKS |
| --- | ---: | ---: | ---: |
| Brokers | 535 | 115 | the node share they take: three pods of 2 GiB and 0.5 vCPU are 6 of the 24 GiB of three m7g.large (214), so 54 |
| Storage, 3 x 20 GB | 7 | 7 | 6 (gp3 EBS, 0.0952) |
| ACLs as code | Kafka's admin API, outside AWS's API; another tool to keep them | the same | `KafkaUser` resources in git, reconciled by Strimzi |
| Who patches | AWS | AWS (t3 is for development) | the Strimzi operator rolls brokers; we upgrade the operator |

## Decision: Strimzi
- **ACLs stay code, in the same shape.** Each service is a `KafkaUser` with `scram-sha-512` authentication and
  `simple` authorization whose ACL list is `infra/kafka/acls.conf`'s lines for that principal (literal and prefix
  patterns, `Read` and `Describe` for its group). A test checks the two never diverge. With MSK the ACLs would live
  in the brokers only, applied by a separate tool through the admin API, and drift would show only at runtime.
- **The same Kafka and the same tests.** 4.3.1 in KRaft on both the laptop and EKS; the charts' kind test in CI
  (section 2) runs the same Strimzi resources, so what CI proves is what staging runs. MSK cannot run in kind.
- **Cost.** A fifth of MSK on m7g.large. MSK's t3.small is priced near Strimzi but is not meant for production, and
  production would then differ from staging.
- **Operational load is real and accepted**: Strimzi's operator handles rolling restarts, certificate renewal and
  configuration; we own the operator's upgrades, the brokers' volumes (gp3, one per broker, in its zone) and
  rebalancing, for which Cruise Control is enabled (`KafkaRebalance` on demand).
- **Layout**: a `KafkaNodePool` of three combined controller and broker nodes, one per zone (rack awareness on
  `topology.kubernetes.io/zone`), `min.insync.replicas=2` with replication factor 3, so a zone lost keeps every
  topic writable. TLS on the listener with a certificate from cert-manager's internal issuer (ADR 0039's names),
  SCRAM over it as on the laptop.

## Consequences
- A broker is a pod: its loss and a zone's loss are section 5's experiments, with the auditor.
- The services' passwords come from Strimzi's generated secrets (one per `KafkaUser`), mounted as `kafka_password`
  as today; External Secrets is not involved for these.
- Moving to MSK later would mean an ACL tool and SCRAM secrets in Secrets Manager; the services would not change.
