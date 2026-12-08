# Architecture Decision Records

Short records of the decisions that shaped this system: the context, what was decided, and what it costs.
Format: [Michael Nygard's template](https://cognitect.com/blog/2011/11/15/documenting-architecture-decisions).

| ADR | Decision | Status |
| --- | --- | --- |
| [0001](0001-database-per-service.md) | One database per service | Accepted |
| [0002](0002-independent-service-builds.md) | Independent service builds, no shared library | Accepted |
| [0003](0003-kafka-kraft-as-event-backbone.md) | Kafka in KRaft mode as the event backbone | Accepted, secured and in the default stack by 0022 (built in Phase 4) |
| [0004](0004-double-entry-append-only-ledger.md) | Double-entry, append-only ledger with database-enforced invariants | Accepted |
| [0005](0005-transfer-concurrency-strategy.md) | Transfer concurrency control: ordered pessimistic locking vs conditional UPDATE | Accepted |
| [0006](0006-idempotency-keys.md) | Transactional idempotency keys with advisory locks | Accepted |
| [0007](0007-money-rounding-and-fx-quotes.md) | Exact decimal money, HALF_EVEN rounding, and locked FX quotes | Accepted |
| [0008](0008-freight-quotes-and-chargeable-weight.md) | Freight quotes, industry chargeable weight, and Incoterms 2020 allocation | Accepted |
| [0009](0009-shipment-state-machine-and-tracking.md) | Shipment state machine, out-of-order tracking events, and optimistic locking | Accepted |
| [0010](0010-unlocked-system-accounts.md) | System accounts are posted to without a row lock | Accepted |
| [0011](0011-holds-authorise-capture-release.md) | Holds: authorise, capture, release | Accepted |
| [0012](0012-shipment-payment-saga.md) | Paying for a shipment: a saga with unknown outcomes | Accepted |
| [0013](0013-http-client-and-resilience-policy.md) | HTTP client and resilience policy for calls to banking-service | Accepted |
| [0014](0014-api-contract-tests.md) | API contract tests: a committed OpenAPI document on both sides | Accepted |
| [0015](0015-gateway-edge-policy.md) | Gateway edge policy | Accepted |
| [0016](0016-identity-provider-organisations-and-roles.md) | Identity provider: Keycloak, organisations and roles | Accepted |
| [0017](0017-authentication-at-the-gateway-and-in-every-service.md) | Authentication at the gateway and in every service: token relay, not trusted headers | Accepted |
| [0018](0018-object-level-authorisation.md) | Object-level authorisation and the policy table | Accepted, table revised by 0021 |
| [0019](0019-service-to-service-credentials.md) | Service-to-service credentials and secrets | Accepted |
| [0020](0020-caller-scoped-idempotency-and-audit-actors.md) | Caller-scoped idempotency keys and audit actors | Accepted |
| [0021](0021-four-eyes-approvals-for-operator-money-operations.md) | Four-eyes approvals for operator money operations | Accepted |
| [0022](0022-kafka-authentication-acls-and-topics.md) | Kafka authentication, ACLs and topic ownership | Accepted |
| [0023](0023-event-envelope-and-schema-evolution.md) | Event envelope, JSON Schema contracts and schema evolution | Accepted |
| [0024](0024-personal-data-stays-out-of-events.md) | Personal data stays out of events | Accepted |
| [0025](0025-transactional-outbox-relay.md) | Transactional outbox with a polling relay | Accepted |
| [0026](0026-consumer-idempotency-retries-and-ordering.md) | Consumers: idempotency, retries, dead letters and ordering | Accepted |
| [0027](0027-notification-service.md) | notification-service: emails in German and English, at most once | Accepted |
| [0028](0028-logistics-reacts-to-banking-hold-events.md) | logistics reacts to banking's hold events; payment commands stay HTTP | Accepted |
| [0029](0029-memory-budgets-and-jvm-sizing.md) | Memory budgets per container, and JVM sizing from each limit | Accepted |
| [0030](0030-opentelemetry-and-trace-propagation.md) | OpenTelemetry in every service, and one trace per booking through outboxes and Kafka | Accepted |
| [0031](0031-collector-sampling-and-redaction.md) | An OpenTelemetry Collector in front of the backends: tail sampling, redaction, infrastructure metrics | Accepted |
| [0032](0032-observability-stack.md) | The observability stack: separate Grafana, Prometheus, Tempo, Loki and Alertmanager behind a profile | Accepted |
| [0033](0033-slos-and-burn-rate-alerting.md) | SLOs on what customers feel, multi-window burn-rate alerts, and a fire drill | Accepted |
| [0034](0034-live-reference-exchange-rates.md) | Daily ECB reference rates, NAD under the CMA peg, a Bank of Namibia cross-check, and quarantine | Accepted |
| [0035](0035-duties-and-import-vat-estimate.md) | Duties and import VAT: an estimate from dated tariff subsets, with the EU-SADC EPA preference | Accepted |
| [0036](0036-duties-and-taxes-as-disbursements.md) | Duties and import VAT are disbursements in the ledger, never revenue | Accepted |
| [0037](0037-dcsa-track-and-trace.md) | Carrier tracking in DCSA Track and Trace 2.2: signed webhooks, a polling fallback, and a carrier simulator | Accepted |
| [0038](0038-namibian-duties-in-their-own-hold.md) | Duties into Namibia are collected in NAD, in a hold of their own | Accepted |
| [0039](0039-internal-ca-and-short-lived-certificates.md) | An internal CA with short-lived certificates, renewed by one agent | Accepted |
| [0040](0040-tls-on-every-hop-and-mutual-tls-between-services.md) | TLS on every hop, mutual TLS between the services | Accepted |
| [0041](0041-least-privilege.md) | Least privilege: database roles, containers, consoles | Accepted |
| [0042](0042-bounded-public-inputs.md) | Bounded public inputs: webhook budgets, JSON limits, timeouts, headers, ZAP | Accepted |
| [0043](0043-signed-images-and-a-pinned-supply-chain.md) | Signed images and a pinned supply chain | Accepted |
| [0044](0044-invariant-auditor.md) | The invariant auditor | Accepted |
| [0045](0045-load-soak-and-chaos.md) | Load, soak and chaos: measured on hosted runners, each ending with the auditor | Accepted |
| [0046](0046-point-in-time-recovery.md) | Point-in-time recovery | Accepted |
| [0047](0047-runtime-base-images-compared.md) | Runtime base images compared: Alpine stays | Accepted |
| [0048](0048-migrations-apart-from-the-services.md) | Migrations apart from the services, and an owner that is no superuser | Accepted |
| [0049](0049-a-bounded-connection-pool-at-the-edge.md) | A bounded connection pool at the edge | Accepted |
| [0050](0050-opentofu-for-infrastructure-as-code.md) | OpenTofu for infrastructure as code | Accepted |
| [0051](0051-rds-an-instance-per-database.md) | RDS PostgreSQL: a Multi-AZ instance per database | Accepted |
| [0052](0052-network-three-zones-and-a-regional-nat-gateway.md) | Network: three zones, and a regional NAT gateway | Accepted |
| [0053](0053-eks-karpenter-on-graviton.md) | EKS 1.37, Karpenter, Graviton nodes and Pod Identity | Accepted |
| [0054](0054-kafka-on-eks-with-strimzi.md) | Kafka on EKS with Strimzi, not Amazon MSK | Accepted |
| [0055](0055-the-rate-limiter-on-elasticache-for-valkey.md) | The rate limiter on ElastiCache for Valkey | Accepted |
| [0056](0056-backups-in-locked-vaults.md) | Backups in locked vaults, in a second region | Accepted |
| [0057](0057-the-edge-alb-waf-and-client-addresses.md) | The edge: a delegated zone, an ALB with WAF, and the client's address | Accepted |
| [0058](0058-cert-manager-for-the-internal-ca-on-kubernetes.md) | cert-manager for the internal CA on Kubernetes | Accepted |
| [0059](0059-keycloak-on-kubernetes-operator-two-instances.md) | Keycloak on Kubernetes: the Operator, two instances across zones | Accepted |
| [0060](0060-gitops-argo-cd-external-secrets-promotion-by-digest.md) | GitOps: Argo CD, External Secrets, and promotion by digest | Accepted |
| [0061](0061-signed-images-enforced-at-admission.md) | Signed images enforced at admission, with Kyverno | Accepted |
| [0062](0062-migrations-expand-then-contract.md) | Migrations: expand, then contract | Accepted |
| [0063](0063-scaling-cpu-for-http-kafka-lag-for-consumers.md) | Scaling: CPU for the HTTP services, Kafka lag for the consumer | Accepted |
| [0064](0064-ci-cd-to-aws-oidc-plans-on-pull-requests-approved-applies.md) | CI/CD to AWS: OIDC, plans on pull requests, approved applies, a check after each deploy | Accepted |
| [0065](0065-observability-in-the-cloud.md) | Observability in the cloud: the in-cluster stack, and CloudWatch for what only AWS sees | Accepted |
| [0066](0066-staging-in-time-boxed-sessions.md) | Staging in time-boxed sessions: a standing root, an ordered teardown, a hard stop on spending | Accepted |
| [0067](0067-section-5-run-from-a-session-runner.md) | Section 5 from a session runner: faults from the owner's machine, load from inside the cluster | Accepted |
