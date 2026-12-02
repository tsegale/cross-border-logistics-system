# 51. RDS PostgreSQL: a Multi-AZ instance per database

Date: 2026-12-03 · Status: Accepted · Phase 8, section 1 · Builds on ADRs 0041 (roles), 0046 (backups), 0048 (owner)

## Context
On the laptop each service has its own PostgreSQL 17 container (banking, logistics, notification, Keycloak's), with
pgBackRest archiving to the object store (ADR 0046). On AWS they move to RDS. Database per service stays a rule; the
question is whether the four databases share an instance or each gets one, and which Multi-AZ form.

## Sources, checked 2026-12-03
- AWS Price List API, eu-central-1, RDS for PostgreSQL, on demand, per hour: db.t4g.small 0.037 Single-AZ, 0.074
  Multi-AZ; db.t4g.medium 0.074 and 0.149; db.m7g.large 0.200 and 0.401; db.m8g.large Multi-AZ 0.400. gp3 storage
  0.137 per GB-month Single-AZ, 0.274 Multi-AZ, 0.411 for a Multi-AZ DB cluster (readable standbys).
- RDS User Guide, Multi-AZ DB instance: one standby in another zone, which "can't" serve reads. Multi-AZ DB cluster:
  a writer and two readers in three zones, failover time depending on replica lag.
- RDS User Guide, replicating automated backups: snapshots and transaction logs replicated to another Region for
  point-in-time restore there; "isn't supported for Multi-AZ DB clusters"; for an encrypted instance RDS needs a KMS
  key in the destination Region.
- RDS User Guide, PostgreSQL SSL: `rds.force_ssl` defaults to 1 from PostgreSQL 15; clients verify against the
  global bundle `https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem`.

## Decision
- **An instance per database**: banking, logistics, notification and Keycloak each get a Multi-AZ DB instance.
  - *Blast radius.* Point-in-time recovery restores an instance, not a database. With the ledger beside logistics,
    restoring logistics to before a bad migration would roll banking back too, and the two would then disagree about
    every hold (the invariant auditor checks exactly that). Phase 7's drills restore one database at a time; an
    instance each keeps that true on AWS. A noisy neighbour (the notification backlog, Keycloak's sessions) cannot
    take the ledger's connections, IOPS or memory.
  - *Cost.* Four instances cost four times one. Staging runs db.t4g.small (2 GiB; the laptop's containers peak under
    200 MiB, ADR 0029); production db.m7g.large. The scaled-down estimate (docs/benchmarks/cloud-cost.md) puts all
    four databases on one Single-AZ instance, the configuration to use when cost wins.
- **Multi-AZ DB instance, not cluster.** The cluster's readable standbys are of no use to services that read their
  own writes, it costs half again per GB of storage and a third instance, and its automated backups cannot be
  replicated to a second Region, which section 1's backups require.
- **Encryption and TLS.** Storage encrypted with a customer-managed KMS key per environment; `rds.force_ssl = 1` set
  explicitly in a parameter group (not left to the default); clients use `sslmode=verify-full` with the global
  bundle, mounted into the services like the internal CA's root (ADR 0039).
- **Roles as on the laptop (ADRs 0041, 0048).** RDS's master user is no superuser (`rds_superuser`), and its
  password is managed by RDS in Secrets Manager (`manage_master_user_password`), so it never passes through OpenTofu's
  state. It is used once per database, by a Kubernetes Job before the migrations, to create the owner, the app role and
  `monitoring` exactly as `infra/postgres/roles.sh` does; the services never see it.
- **Backups**: automated backups with point-in-time recovery (7 days in staging, 35 in production), replicated to
  eu-west-1 with a KMS key there, and AWS Backup copies into a vault under Vault Lock (ADR on backups).

## Consequences
- pgBackRest stays the laptop's mechanism; on AWS, RDS's own backups replace it and the restore drill moves to RDS
  (docs/benchmarks/restore.md gets an RDS section).
- A failover moves the instance's address: the JVMs cache DNS for 5 s (ADR 0045) and Hikari retries, measured in the
  chaos section.
- Four instances are four maintenance windows and four parameter groups, all from one module.
