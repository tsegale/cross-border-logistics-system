# FreightFlow: Cross-Border Logistics System

[![CI](https://github.com/tsegale/cross-border-logistics-system/actions/workflows/ci.yml/badge.svg)](https://github.com/tsegale/cross-border-logistics-system/actions/workflows/ci.yml)

A production-grade backend for a freight forwarder on the Walvis Bay (Namibia) to Hamburg (Germany) corridor.
Customers get quotes, book shipments, follow their containers through carriers' tracking events and customs, and pay
in `NAD`, `ZAR` or `EUR`. Every cent moves through a double-entry ledger, every outside source (exchange rates,
tariffs, carriers) is treated as something that can fail or lie, and every claim below is measured, tested in CI or
written down as a decision.

**Java 21 · Spring Boot 4.2 · Spring Cloud Gateway · PostgreSQL 17 · Kafka · Keycloak · OpenTelemetry · Docker ·
Kubernetes · OpenTofu on AWS · GitHub Actions**

| 4 services | 67 ADRs | 144 test classes | 29 CI checks on every commit | 444 commits |
| :---: | :---: | :---: | :---: | :---: |

## What it does, and what makes it hard

- **Money that cannot go wrong.** An append-only, double-entry ledger enforced by the database itself (triggers, a
  deferred balance check). Holds that authorise, capture and release, idempotency keys on every write, FX at
  exchange rates fetched from the ECB with the NAD:ZAR peg checked, and four-eyes approval for any operator moving
  money. ([ADR 0004](docs/adr/0004-double-entry-append-only-ledger.md),
  [0011](docs/adr/0011-holds-authorise-capture-release.md),
  [0021](docs/adr/0021-four-eyes-approvals-for-operator-money-operations.md),
  [0034](docs/adr/0034-live-reference-exchange-rates.md))
- **A payment saga across services.** Booking in logistics, payment in banking: a command outbox with leases,
  retries on unknown outcomes and parking, so a timeout never pays twice and never loses a payment.
  ([ADR 0012](docs/adr/0012-shipment-payment-saga.md), [0025](docs/adr/0025-transactional-outbox-relay.md))
- **Events with guarantees.** A transactional outbox into Kafka (SCRAM, ACLs, versioned JSON Schemas, no personal
  data), idempotent consumers, retry topics and dead letters, and a notification service that mails in German and
  English at most once. ([ADR 0023](docs/adr/0023-event-envelope-and-schema-evolution.md),
  [0026](docs/adr/0026-consumer-idempotency-retries-and-ordering.md))
- **Real trade rules.** EU import duty and VAT from TARIC, the SACU tariff for Namibia, and the EU-SADC EPA
  preference applied only with a proof of origin. Duties are held as a liability, never booked as revenue. Carrier
  tracking comes in as DCSA Track & Trace webhooks, each checked by its HMAC signature, and container numbers are
  checked against ISO 6346. ([ADR 0035](docs/adr/0035-duties-and-import-vat-estimate.md),
  [0036](docs/adr/0036-duties-and-taxes-as-disbursements.md), [0037](docs/adr/0037-dcsa-track-and-trace.md),
  [worked example](#worked-example-namibian-hake-into-hamburg-with-and-without-the-proof-of-origin))
- **Security in depth.** Keycloak with organisations and roles, tokens checked at the gateway and again in every
  service, object-level authorisation (another customer's shipment is a 404), mutual TLS between services, least-privilege
  database roles, bounded inputs, signed images with provenance. ([threat model](docs/threat-model.md))
- **Operable.** OpenTelemetry traces, metrics and logs; SLOs with burn-rate alerts, each with a runbook; an invariant
  auditor that proves the books balance after any failure; point-in-time recovery.
  ([ADR 0044](docs/adr/0044-invariant-auditor.md), [runbooks](docs/runbooks/))
- **Cloud-ready.** OpenTofu for AWS in Frankfurt across three zones (EKS, Multi-AZ RDS, Strimzi Kafka, Valkey,
  WAF), Argo CD with signed-image admission, and CI/CD with no stored cloud keys. The charts run on a Kubernetes
  cluster in CI on every pull request. The measured AWS sessions are planned and not yet run.
  ([Phase 8 report](docs/phase-8-report.md), [deployment](docs/deployment.md))

![One booking's trace across the gateway, logistics, banking and Kafka](docs/images/observability-booking-trace.png)

## Measured

| What | Result | Details |
| --- | --- | --- |
| Throughput | 96 bookings a second accepted within the 500 ms SLO and paid as fast as they arrive, in three runs out of three (4-vCPU runner, AMD EPYC 9V74) | [knee](docs/benchmarks/knee.md) |
| Soak | 2 hours, 36,000 bookings, none failed; p95 between 18.8 and 22.7 ms | [soak](docs/benchmarks/soak.md) |
| Chaos | 8 faults (a service killed, the broker killed, a network partition, a slow database, Keycloak down, Redis down, clock skew, a certificate expiring): every accepted booking settled, every invariant held | [chaos](docs/chaos/README.md) |
| Kubernetes | Three services rolled under load: 961 bookings, none failed. A node drained, a broker and a Keycloak pod lost, each ending with a clean audit | [Phase 8 report](docs/phase-8-report.md) |
| Recovery | Point-in-time restore serving again in 38.5 s; a crash right after it holds and pays nothing twice | [restore](docs/benchmarks/restore.md) |
| Start | One `docker compose up -d --wait`, about 100 s cold on a 4-vCPU runner; the smoke test then makes 106 calls as every persona | [cold start](docs/benchmarks/cold-start.md), [smoke test](docs/smoke-test.md) |

## Bugs it caught in itself

Load tests, chaos experiments and reviews found these before any user could. Each fix has a regression test.

- **Payments capped at 40 a second.** The payment relay sent one batch of 20 every 500 ms while the gateway accepted
  bookings five times faster; one load run left 87,265 bookings waiting to be paid. The relay now keeps going while
  batches come back full, and the knee counts a rate only if payment keeps up.
  ([ADR 0045](docs/adr/0045-load-soak-and-chaos.md))
- **A restore that brought money back.** A crash soon after a point-in-time restore replayed history the restore had
  undone, and ten shipments ended up holding money twice. A restored database now reports healthy only once its new
  timeline is archived and backed up, and the worst case is a test.
  ([ADR 0046](docs/adr/0046-point-in-time-recovery.md))
- **A superuser password in every service.** Migrations ran inside each service as the database superuser, so a
  compromised service could drop the ledger's triggers. Migrations now run in a one-shot container as an owner without
  superuser rights, and CI fails if a running service can reach that password.
  ([ADR 0048](docs/adr/0048-migrations-apart-from-the-services.md))
- **A 500 during a node drain.** A drain experiment on Kubernetes failed 1 booking in 1,442. The likely cause: the
  gateway's pool limited how long a connection sat idle, not how long it lived, so a busy one outlasted a stopping
  pod. Connections now live 15 s against a 25 s shutdown, and a dropped one answers 502 with a resend on the same
  `Idempotency-Key`.
  ([ADR 0049](docs/adr/0049-a-bounded-connection-pool-at-the-edge.md))
- **Security events silently dropped.** A field logged twice made the log encoder throw, and every 401 and 403 event
  vanished without failing anything. Tests now fail on any logging error.

## Where to start reading

1. [Architecture](#architecture) and the [ADR index](docs/adr/README.md): every non-obvious decision: its context,
   what was decided and what it costs.
2. The ledger: [ADR 0004](docs/adr/0004-double-entry-append-only-ledger.md), then `banking-service`.
3. The payment saga: [ADR 0012](docs/adr/0012-shipment-payment-saga.md), then `logistics-service`'s payment package.
4. [Threat model](docs/threat-model.md) and [Phase 8 report](docs/phase-8-report.md).
5. [Quickstart](#quickstart) to run it on a laptop: Docker only.

The sections below go phase by phase, newest first.

## Architecture

```
                    ┌──────────────────────────┐
  client ─HTTPS─▶  │ api-gateway        :8080 │   routes /api/v1/**, /docs/banking/**, /docs/logistics/**
                    └─────┬───────────────┬────┘
                          │               │
             ┌────────────▼───┐       ┌───▼──────────────┐
             │ banking  :8081 │◀──────│ logistics  :8082 │   holds, captures, releases: internal, not via the gateway
             │ ledger, FX     │       │ quotes, tracking │
             └───────┬────────┘       └────────┬─────────┘
                     │                         │
              ┌──────▼──────┐           ┌──────▼──────┐
              │ banking-db  │           │ logistics-db│     one PostgreSQL per service (ADR 0001)
              └─────────────┘           └─────────────┘
                     │                         │
                     └── outbox ──▶ Kafka (KRaft, SCRAM, ACLs) ◀── outbox ──┘
                                        │            │
                                        │            └──▶ logistics (hold.expired, hold.captured)
                                        ▼
                          notification-service :8083 ──SMTP──▶ Mailpit     (Phase 4; own Postgres)
```

## Phase 8: on AWS, from code

Phase 8 runs the same system the way a German fintech or logistics company would: on AWS in Frankfurt
(eu-central-1), across three availability zones, from code, deployed by GitOps, with no long-lived cloud credential
and backups that an attacker who owns the account cannot delete. The laptop stack is unchanged:
`docker compose up -d --wait` still starts it.

```
                       staging.freightflow.mrparata.codes (Route 53, delegated; ACM, CAA: Amazon only)
                                              │ HTTPS, TLS 1.3/1.2
  client ──▶ AWS WAF (reputation, common rules, per-source rates) ──▶ ALB (public subnets, 3 zones)
                                              │ HTTPS to pod IPs (TargetGroupBinding)
  ┌──────────── VPC 10.40.0.0/16, private subnets in eu-central-1a / 1b / 1c ────────────────────────────┐
  │  EKS 1.37: 3 × m7g.large system nodes, Karpenter's Graviton nodes for everything else                │
  │                                                                                                        │
  │   api-gateway ×2-6 ──mTLS──▶ banking ×2-6 ◀──mTLS── logistics ×2-6      notification ×2-6 (KEDA, lag)   │
  │        │                         │                      │                        │                      │
  │        │ TLS + AUTH              └────── Kafka (Strimzi, 3 brokers, 1 per zone, RF 3, minISR 2) ◀──┘     │
  │        ▼                                                                                               │
  │   ElastiCache Valkey          Keycloak ×2 (operator, 1 per zone)    cert-manager (internal CA, 24 h)    │
  │   (primary + replica)         Argo CD · Kyverno (signed images only) · External Secrets · KEDA         │
  │                               Prometheus · Alertmanager · Grafana · Loki · Tempo · OTel agent+gateway  │
  │                                                                                                        │
  │   RDS PostgreSQL 17, Multi-AZ, one instance per database: banking · logistics · notification · keycloak │
  │   egress: one regional NAT gateway; S3 gateway endpoint                                                │
  └────────────────────────────────────────────────────────────────────────────────────────────────────────┘
        │ secrets: Secrets Manager (KMS)         │ backups: AWS Backup, Vault Lock (compliance mode)
        ▼                                        ▼
   External Secrets ──▶ Kubernetes Secrets    vault eu-central-1 (continuous, PITR) ──copy──▶ vault eu-west-1
                                              RDS automated backups ──replicated──▶ eu-west-1

  GitHub Actions ──OIDC──▶ plan role (pull requests) · apply role (main, approved) · verify role (after a deploy)
  CloudWatch alarms (RDS, Valkey, ALB, WAF, NAT, Backup) ──▶ SNS (KMS) ──▶ email;   AWS Budgets ──▶ email
```

- **Infrastructure as code** (ADRs 0050 to 0057). OpenTofu 1.13 in modules (network, EKS, RDS, Valkey, edge, backup,
  KMS, alarms) and three roots (bootstrap, the standing root, staging), state in a versioned, KMS-encrypted S3 bucket with OpenTofu's own state encryption on top.
  Every generated password is ephemeral and written through write-only arguments, so it reaches Secrets Manager and
  never the state or a plan; CI fails a plan whose state holds one (ADR 0064).
- **No single point of failure** in the request path: two or more replicas of everything, spread over the three
  zones; Multi-AZ RDS; Valkey with automatic failover, replacing Phase 7's single Redis; two Keycloak instances
  sharing sessions, replacing Phase 7's single Keycloak (ADRs 0051, 0054, 0055, 0059); a regional NAT gateway (ADR
  0052).
- **GitOps** (ADRs 0060, 0061). Argo CD syncs the cluster from git in waves: operators, secrets, each database's
  owner role, each service's migrate Job (ADR 0048), then the service. A deploy is a commit that changes an image's
  digest; a rollback reverts it. Kyverno admits FreightFlow's images only by digest and only with a keyless signature
  from `ci.yml` on main.
- **Migrations that never break the running release** (ADR 0062): expand, then contract, checked statically on every
  pull request, and the last published release is started on the new schema in CI.
- **Scaling** (ADR 0063): CPU for the HTTP services, consumer lag for notification (KEDA); every pool sized so
  (maximum replicas + one surging) × pool stays inside the database's connection limit
  (`scripts/connection_budget.py`).
- **Backups that survive the account** (ADR 0056): RDS's own backups replicated to eu-west-1, plus AWS Backup in
  compliance-mode locked vaults in both regions, which not even the root user can empty early.
- **Staging in time-boxed sessions** (ADR 0066): built and torn down the same day, never left up. What a session must
  not lose (DNS, the certificate, keys, locked vaults, secrets filled by hand, the budget) is a standing root applied
  once; a teardown removes services, platform and nodes in order before `tofu destroy`, then fails on anything outside
  the expected leftovers, and runs by itself at 22:00 Windhoek time. At 100 % of the budget an AWS Budgets action denies
  CI's apply role.
- **CI/CD without keys** (ADR 0064): GitHub's OIDC token assumes a read-only plan role on pull requests, an apply role
  only from main in an environment the owner approves, and a verify role that runs the smoke test and the invariant
  auditor against staging after each deploy. Every infrastructure pull request gets fmt, validate, tflint, Trivy, the
  plan and the cost difference.
- **Observability as on the laptop** (ADR 0065): the same rules, promtool tests and dashboards, in the cluster;
  CloudWatch alarms for what only AWS sees.
- **Failure in the cloud, ready to run** ([cloud-sessions.md](docs/chaos/cloud-sessions.md)): the laptop's chaos
  method against Kubernetes and AWS (a zone lost, RDS and Valkey failovers, a broker, a Keycloak pod, drained nodes,
  KEDA, a point-in-time restore), the knee as a Job inside the cluster, and a runner that takes a session from the
  bring-up to the leftover check in a fixed order. Every experiment has a dry run; the pod and node faults run on kind
  in CI on every pull request. The loss of the region is a runbook ([region-loss.md](docs/runbooks/region-loss.md)).

What is measured so far, all on GitHub-hosted ubuntu-24.04 runners. In the "Charts on kind" job (run 47971528611): the
charts install on kind and the smoke test passes (106 calls); three services rolled in turn under 4 bookings a second
for 4 minutes, 961 bookings accepted and none failed, every outbox drained and the invariant audit clean; the
admission policy admits the promoted image by digest and refuses it by tag or with another workflow's signature; KEDA
reads the lag of every topic notification consumes. In the "Section 5's experiments on kind" job (run 48548972786), a
Keycloak pod killed, a Kafka broker killed and its node drained, three services rolled, a node drained during a rollout
and a paused consumer each ended with every accepted booking settled and a clean audit. None of the 2,884 bookings made
inside the cluster during the rollout and the drain failed; one of 1,514 from outside did, when the test's port-forward
lost its gateway pod. Earlier runs did fail bookings in the drain, and [the report](docs/phase-8-report.md) says how
many and what changed. Left up, staging would cost about 1,224 USD a month by AWS's price list (about 1.68 USD an hour;
[cloud-cost.md](docs/benchmarks/cloud-cost.md)), so it runs in sessions planned in
[cloud-sessions.md](docs/chaos/cloud-sessions.md). No session has run yet, so the cloud chaos runs, the knee on EKS,
the RDS restore and the time to bring staging up and down ([cloud-up-down.md](docs/benchmarks/cloud-up-down.md)) are
still to be measured. From an empty AWS account to a running system and back: [docs/deployment.md](docs/deployment.md).

## Phase 7: hardening

Phase 7 assumes something will go wrong: a container is compromised, a dependency is tampered with, a database is
lost, traffic exceeds what the stack can take. Each control is tested, and each failure is measured on a GitHub-hosted
runner, never only described.

- **TLS on every hop** (ADR 0039, ADR 0040).
  - An internal CA (step-ca) issues 24 h certificates.
  - One agent renews them live, and every client verifies the name.
  - The services accept mutual TLS only, from the callers they list by name.
  - Postgres, Kafka, Redis, Keycloak, SMTP and the object store take TLS only.
- **Least privilege** (ADR 0041).
  - Each service connects as a role that may change rows only, never the schema. Append-only tables refuse it
    `UPDATE` and `DELETE`.
  - Containers run as non-root on read-only root filesystems, with every capability dropped.
  - Consoles and debug ports are reachable on 127.0.0.1 only.
- **Bounded inputs** (ADR 0042).
  - Every public input has a limit and a test: bodies 1 MB (webhooks 256 KB), headers 16 KB, JSON depth 32, numbers to
    64 digits.
  - Unauthenticated routes have rate budgets of their own.
  - A problem's `detail` never carries an internal message.
- **A pinned, signed supply chain** (ADR 0043, ADR 0047).
  - Every action is pinned to a commit SHA and every image to a digest.
  - On main each image is signed keyless with cosign, with a signed SPDX SBOM and SLSA v1 provenance. CI's stack runs
    only images whose signature and attestations verify.
  - OpenSSF Scorecard runs weekly.
  - A distroless and a chiselled runtime were measured against Alpine, and Alpine stays: Trivy cannot see a chiselled
    image's packages.
- **An invariant auditor** (ADR 0044). The rules the schema cannot express are checked across both services and every
  topic: captured once, ledger reconciled, events gapless and in order. It runs daily and after every chaos
  experiment and restore. A violation pages.
- **Point-in-time recovery** (ADR 0046).
  - pgBackRest archives every database's WAL to an encrypted S3 bucket at least every 60 s.
  - A restore is one command, then `scripts/after_restore.py` puts the stack back in step without paying anything
    twice.
- **Load, soak and chaos** (ADR 0045). Each suite runs on its own runner, and each ends with the auditor.
  - **Chaos:** eight faults, from a killed banking service to an expired certificate, each on at least two hosted
    runners. Every booking settled and every invariant held; bookings succeeded again 4 to 6 s after each fault was
    removed. A Keycloak outage longer than a token's life stops customers until it is back, and a Redis outage
    stops bookings by design ([docs/chaos](docs/chaos/README.md)).
  - **Knee:** 128 bookings a second accepted within the 500 ms SLO and paid as fast as they arrive, on a 4-vCPU
    runner; past it every booking is still accepted and the backlog is paid off at about 220 a second
    ([knee.md](docs/benchmarks/knee.md)).
  - **Restore:** banking serves again 20 to 31 s after a restore, to a point in time or after a crash; a crash
    loses at most the commits since the last archived segment (10 holds, 4.5 s), and nothing is paid or held twice
    ([restore.md](docs/benchmarks/restore.md)).
  - **Soak:** 2 hours at 5 bookings a second, 36,000 bookings, none failed, p95 between 18.8 and 22.7 ms after the
    first ten minutes ([soak.md](docs/benchmarks/soak.md)).
  - **Alerts:** a fire drill triggered all 29 alerts on a hosted runner and every symptom alert resolved
    ([docs/slo.md](docs/slo.md)).
  - **Cold start:** `docker compose up -d --wait` from nothing takes 101 to 104 s on a hosted runner
    ([cold-start.md](docs/benchmarks/cold-start.md)).
- **What the runs found was fixed:** the gateway kept a restarted service's old address for up to 600 s; the payment
  relay capped payments at 40 a second; a crash soon after a point-in-time restore brought back what it had rolled
  back; three JVMs' memory limits were below their worst case. Each has its commit and its ADR line (ADR 0045).

## Phase 6: real-world data

Three outside sources now feed money and shipments: the ECB's exchange rates, the EU's and SACU's tariffs, and the
carriers' container events. Each is checked before it is trusted. No CI job calls any of them: tests use responses
recorded from the real APIs, and compose runs a partner simulator. A weekly workflow checks that the real APIs still
answer the way the recordings say (`live-apis.yml`).

- **Exchange rates** (ADR 0034).
  - The source is the ECB's daily EUR/ZAR reference rate. NAD is ZAR under the Common Monetary Area's 1:1 peg, and
    the Bank of Namibia's own NAD per EUR checks that peg.
  - Every rate is stored once and never overwritten, and every quote and hold records which rate priced it.
  - More than 2 TARGET working days old, a rate refuses FX with `fx-rates-stale` rather than pricing on it.
  - A move over 5 %, a peg breach or a closing-day date quarantines the rate until two operators confirm it.
- **Duties and import VAT** (ADR 0035, ADR 0036).
  - Quotes take goods lines with tariff codes and estimate the duties into Hamburg. The customs value is CIF, the
    duty is the TARIC third-country rate or the EPA preference, and EUSt is 19 % or 7 %. Into Walvis Bay the value
    is FOB, the duty is the SACU rate, and Namibian VAT is 15 % of FOB plus 10 %.
  - The estimate is shown apart from the freight, labelled an estimate, with the tariff's date.
  - When FreightFlow collects it, the booking's hold covers it. The capture splits freight revenue from a
    `CUSTOMS_DISBURSEMENTS` liability in one entry. The assessment, recorded by one operator and confirmed by a
    second, pays customs and charges or refunds the difference.
- **Carrier tracking** (ADR 0037).
  - DCSA T&T 2.2 notifications are verified by their HMAC-SHA256 Notification-Signature, refused when older than
    24 h, deduplicated by eventID, answered at once and turned into milestones afterwards.
  - Carriers that do not push are polled.
  - Containers are ISO 6346 checked.

### Worked example: Namibian hake into Hamburg, with and without the proof of origin

12,000 kg of frozen Cape hake fillets (TARIC 0304 74 11 00), customs value EUR 48,000.00, shipped LCL from Walvis
Bay under FCA. The consignee in Hamburg quotes, so it owes the freight and the duties. Measured by the smoke test on
the laptop stack, 2026-11-24 (Intel Core i5-1135G7):

| | With an approved exporter's origin declaration | Without a proof of origin |
| --- | ---: | ---: |
| Customs value, CIF Hamburg (goods plus freight to the border) | 48,449.75 | 48,449.75 |
| Duty | 0.00 (EU-SADC EPA, D1623/16) | 3,633.73 (7.5 %, R1006/11) |
| Import VAT, 7 % (Anlage 2 Nr. 3 UStG) | 3,401.28 | 3,655.64 |
| Freight (the consignee's legs) | 524.75 | 524.75 |
| **Held on booking** | **3,926.03** | **7,814.12** |

All amounts are in EUR. The proof saves the duty and the VAT on it: EUR 3,888.09 on this consignment. The VAT base
adds to the customs value the duty and EUR 139.96 of costs to the first destination (§ 11 Abs. 3 UStG). At pickup
the capture credits FREIGHT_REVENUE with 524.75 and CUSTOMS_DISBURSEMENTS with the estimate. When customs assesses,
two operators record and confirm the notice, and banking pays the assessed amount out of CUSTOMS_DISBURSEMENTS and
settles the difference with the consignee.

```bash
curl -s https://127.0.0.1:8080/api/v1/quotes -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{
  "origin":"NAWVB","destination":"DEHAM","mode":"SEA_LCL","incoterm":"FCA","payerRole":"CONSIGNEE",
  "packages":[{"lengthCm":120,"widthCm":100,"heightCm":150,"weightKg":500,"quantity":2}],
  "goods":[{"hsCode":"0304741100","description":"Frozen Cape hake fillets","originCountry":"NA","quantity":1200,
            "netWeightKg":12000,"customsValue":48000.00,"customsValueCurrency":"EUR",
            "originProof":{"type":"ORIGIN_DECLARATION","reference":"INV-2026-0412","issuedOn":"2026-11-24",
                           "approvedExporterNumber":"NA/AE/0042"}}]}' | jq .customs
```

## Phase 5: the system explains itself

One booking crosses the gateway, logistics, two outbox tables, banking over HTTP, banking's outbox, Kafka and the
notification service. Each hop now continues the same trace, every service's logs carry its id, and the alerts say what
customers would notice before they do.

```mermaid
flowchart LR
    G[gateway] -->|traceparent| L[logistics]
    L -->|traceparent column| PO[(payment commands)]
    L -->|traceparent column| EO[(event outbox)]
    PO --> PR[payment relay] -->|HTTP| B[banking]
    B -->|traceparent column| BO[(event outbox)] --> BR[relay]
    EO --> ER[relay]
    ER -->|record header| K[[Kafka]]
    BR -->|record header| K
    K --> N[notification] -->|traceparent column| NR[(emails)] --> S[email send]
    G & L & B & N -.OTLP.-> C[OpenTelemetry Collector]
    C -->|tail sampling, redaction| T[Tempo] & LK[Loki]
    P[Prometheus] -.scrape, exemplars.-> G & L & B & N
    C -->|Postgres, Kafka lag, Redis, containers| P
    P --> A[Alertmanager] -->|email| M[(on-call)]
```

- **Memory limits for every container** from measured peaks, each JVM's heap sized from its own limit, Serial GC by
  measurement (ADR 0029). Keycloak went from 1,885 MiB without a limit to 572 under one; the running stack's limits add
  up to 3,728 MiB, and on the laptop's 3.7 GiB VM the stack runs and passes the smoke test (docs/benchmarks/memory.md).
- **One trace per booking** (ADR 0030): Spring Boot's OpenTelemetry starter, a `traceparent` column in every table
  something sends later, Kafka observation on templates and listeners. CI books a shipment and fails unless Tempo has
  one trace with every service and hop (19 spans from the gateway, logistics, banking and notification), Loki has its
  log lines, and Prometheus its business metrics and exemplars (`scripts/trace_booking.py`).
- **No personal data or tokens in telemetry**: ids only on spans, masked SMTP errors, a collector that redacts as a
  second line (ADR 0031), and tests that fail on an email address or bearer token in a span or log line.
- **The observability profile** (ADR 0032): Collector, Tempo, Loki, Prometheus, Alertmanager and Grafana, every image
  pinned, eight dashboards generated from code with a trace or log link on every panel.
- **SLOs and alerts** (ADR 0033, [docs/slo.md](docs/slo.md)): bookings and transfers 99.5 % non-5xx, bookings 95 %
  within 500 ms, emails 99 % within 60 s of the booking; multi-window burn-rate alerts generated from those, symptom
  alerts from parked payments to ledger drift, a promtool test and a [runbook](docs/runbooks/README.md) for each, and a
  fire drill that makes each one fire.

One booking in Grafana: the gateway's request, logistics' transaction, both relays, the call to banking, Kafka and the
email, 19 spans from four services in one trace (CI's trace check, AMD EPYC 9V74 runner):

![One booking's trace in Grafana: 19 spans from the gateway, logistics, banking and notification](docs/images/observability-booking-trace.png)

The booking-to-email dashboard during the fire drill, every panel linked to its traces and logs:

![The booking-to-email dashboard](docs/images/observability-flow-dashboard.png)

Alertmanager's emails during the fire drill, every alert firing once and the symptoms resolved
([docs/slo.md](docs/slo.md#evidence)):

![Alert emails to the on-call address, firing and resolved](docs/images/observability-alert-email.png)

```bash
cp .env.example .env && python scripts/generate_secrets.py
docker compose --env-file .env --env-file infra/observability/observability.env --profile observability up -d --wait
# Grafana: http://127.0.0.1:3000 (dashboards in the FreightFlow folder). Needs an 8 GiB Docker VM (ADR 0029).
```

## Phase 4: events

banking and logistics now tell the rest of the system what happened, and notification-service emails customers about
it in German or English. Nothing is lost when the broker or a relay dies, and no customer gets the same email twice.

```mermaid
flowchart LR
    subgraph logistics-service
      LS[booking, cancellation,<br/>tracking, payment outcome] -->|same transaction| LO[(event_outbox)]
      LO --> LR[relay]
      HC[hold events consumer] -->|REAUTHORISE| PC[(payment outbox)]
    end
    subgraph banking-service
      BS[hold, capture, release,<br/>expiry, journal entry,<br/>approval] -->|same transaction| BO[(event_outbox)]
      BO --> BR[relay]
    end
    LR -->|acks=all, idempotent| T1[[freightflow.shipment.v1]]
    BR -->|acks=all, idempotent| T2[[freightflow.hold.v1]]
    BR --> T3[[account / journal-entry /<br/>approval .v1]]
    T2 -->|group logistics-service| HC
    T1 -->|group notification-service| N[notification-service]
    T2 -->|group notification-service| N
    N -->|retry topics, then DLT| N
    N -->|SMTP| M[(Mailpit)]
```

- **Contracts** (ADR 0023). One envelope for every event (UUIDv7 `eventId`, per-aggregate `sequence`, actor, request
  id) and a JSON Schema per type in [`docs/events/`](docs/events/), catalogued in [`docs/events.md`](docs/events.md).
  Producer tests validate every event the services write; consumer tests deserialise every example; CI refuses a
  schema change that is not compatible with `main`. JSON Schema in the repository over Avro on a registry, for the
  reasons in the ADR.
- **No personal data in events** (ADR 0024). Ids, amounts, states and codes only: a retained, replayed log is out of
  reach of an erasure request. A schema that marks or names personal data fails the build.
- **Transactional outbox** (ADR 0025) in both services: the event row commits with the change; a polling relay
  publishes with an idempotent `acks=all` producer, one event per aggregate in flight (order kept across instances),
  marks rows only after the acknowledgement and prunes them after seven days. logistics' payment commands and its
  events share one claim mechanism. Tested against a real broker: paused, a relay dying between send and mark, four
  relays racing. Measured against Debezium on the same outbox: tuned to a 50 ms poll it is about 50 ms faster
  at p50, slower to recover from an outage, and one more process per database; the relay stays.
- **logistics reacts to what banking did on its own** (ADR 0028): an expired hold on a shipment waiting for pickup is
  re-authorised; a capture logistics never asked for raises an alert metric. Payment commands stay HTTP.
- **notification-service** (ADR 0026, ADR 0027): its own Postgres; settings and history per organisation
  (`/api/v1/notification-settings`, `/api/v1/notifications`, through the gateway, matrix-tested); processed events by
  id; non-blocking retry topics, a dead-letter topic, and `/api/v1/dead-letters` to list and redrive (the operator is
  recorded); stale status events dropped by `sequence`; an email is sent at most once, even if its sender crashes.
- **Operations**: outbox backlog, age and lag, consumer lag, dead letters, emails sent and failed, each with the
  condition that should page someone ([`docs/operations.md`](docs/operations.md)).

### What it guarantees, and how it is tested

| Guarantee | Test |
| --- | --- |
| Every event matches its schema and carries no personal data | `EventContractIntegrationTest` (banking, logistics), `EventSchemaFilesTest`, `theBookingEventCarriesNothingOfTheParties`, CI "Event schemas stay compatible" |
| An event exists if and only if its change committed | the outbox row is written in the change's transaction; a replayed request writes no second event (`aReplayedRequestWritesNoSecondEvent`) |
| Broker down: events wait, nothing is lost, order holds | `eventsWaitWhileTheBrokerIsDownAndAllArriveInOrderOnceItIsBack` (paused broker, both services) |
| A relay that dies after sending sends again, never skips | `aRelayThatDiesBeforeMarkingSendsTheEventAgainAndNeverSkipsOne` |
| Racing relays keep every aggregate in order | `relaysRacingOnSeveralInstancesKeepEveryAggregateInOrder` (4 relays, 64 events) |
| A duplicate event changes nothing | `aRedeliveredExpiryChangesNothingTheSecondTime`, `aReplayedEventSendsNoSecondEmail`, CI smoke test |
| An expired hold before pickup is re-authorised | `anExpiredHoldOfAShipmentAwaitingPickupIsAuthorisedAgain` |
| A failing event is retried, dead-lettered and redriven | `aHoldEventForAnUnknownShipmentIsRetriedThenDeadLetteredAndRedrivenOnceTheShipmentIsKnown` |
| An email is never sent twice | `anEmailWhoseSenderDiedWhileSendingIsNeverSentAgain`, unique `(event_id, recipient)` |

### Example email

Rendered from the templates for a booking by Hanseatic Imports (the CI smoke test waits for this subject in Mailpit):

```
Subject: Sendung gebucht: FF-00010003-0

Guten Tag,

Ihre Sendung FF-00010003-0 von NAWVB nach DEHAM ist gebucht. Der Frachtbetrag wird auf Ihrem Konto reserviert
und erst bei Abholung belastet.

Sendungsnummer: FF-00010003-0
Strecke: NAWVB → DEHAM
Betrag: 524,75 €
Geplante Abholung: 27.11.2026

Mit freundlichen Grüßen
Ihr FreightFlow-Team
```

The same email for an English-speaking organisation says `Amount: €524.75` and `Planned pickup: 27 Nov 2026`; both
are also sent as HTML.

## Phase 3: every request has an identity

Until Phase 3 anyone who could reach the gateway could move money out of any account. Now every request carries a
Keycloak token, the gateway and each service validate it themselves, and each service checks that this caller may
touch this specific account, hold or shipment.

```mermaid
sequenceDiagram
    autonumber
    participant C as customer-namib-exports
    participant K as Keycloak
    participant G as api-gateway
    participant L as logistics-service
    participant B as banking-service
    C->>K: login (code flow + PKCE, organisation member)
    K-->>C: access token (5 min, RS256, aud gateway/banking/logistics, roles, organisation id)
    C->>G: POST /api/v1/shipments (Bearer token, Idempotency-Key)
    G->>G: validate, strip X-User-*/X-Org-*, rate limit per caller
    G->>L: same token relayed, X-Request-Id
    L->>L: validate for aud logistics-service; booking org = token's org
    L->>K: client credentials (logistics-service)
    K-->>L: token (aud banking-service, scope banking.holds)
    L->>B: POST /api/v1/holds (payerOrganizationId, onBehalfOfSubject)
    B->>B: scope banking.holds? payer account owned by that org? else 404
```

### Personas (realm `freightflow`, ADR 0016)

| Persona | Kind | What it may do |
| --- | --- | --- |
| `customer-namib-exports`, `customer-hanseatic-imports` | person, member of one organisation | its organisation's accounts, quotes and shipments only; another organisation's are a 404 |
| `operator` | person | deposits, reversals, accounts for any organisation, carrier assignment, parked payment retries |
| `auditor` | person | reads everything, changes nothing |
| `carrier-walvis-haulage` | client credentials | tracking events and reads for the shipments assigned to it |
| `logistics-service` | client credentials | holds in banking, and nothing else (scope `banking.holds`) |

```bash
python scripts/generate_secrets.py                  # once: passwords and client secrets into secrets/
scripts/token.sh customer-namib-exports             # a real access token on stdout
scripts/token.sh operator --claims                  # the decoded claims
TOKEN=$(scripts/token.sh customer-namib-exports)
curl -H "Authorization: Bearer $TOKEN" https://127.0.0.1:8080/api/v1/shipments
```

### What it guarantees, and how it is tested
- **No endpoint answers without a valid token** except the public tracking view and health; a request sent straight
  to a service, around the gateway, is refused too: each service validates the token for its own audience (ADR 0017).
- **Object-level authorisation** (OWASP API1, ADR 0018): the policy table below is data in each service's
  `AuthorisationMatrixTest`, run for every endpoint, role and own/foreign object (208 cases in banking, 91 in
  logistics). A foreign object is the same 404 as a missing one.
- **Service-to-service credentials** (ADR 0019): holds need logistics' own client-credentials token. With Keycloak
  paused, payment commands stay pending and nothing is lost or duplicated (`BankingFaultInjectionTest`).
- **Caller-scoped idempotency and audit actors** (ADR 0020): two tenants with the same key never collide; every
  journal entry, hold, booking, cancellation, tracking event and payment retry records who made it.
- **The edge**: forgeable identity headers stripped, per-caller rate limits on money-moving routes failing closed,
  401/403/429/503 problems, security events logged without tokens. **Secrets** only in `secrets/`, compose secrets
  and the config tree; no default in `application.yml`; only the gateway and Keycloak publish a port.
- **STRIDE threat model** per trust boundary, each threat mapped to its control and test: [`docs/threat-model.md`](docs/threat-model.md).

| Endpoint | Customer (own / foreign) | Operator | Auditor | Carrier (assigned) | logistics-service | Anonymous |
| --- | --- | --- | --- | --- | --- | --- |
| Accounts, statements, FX quotes, journal entries | own / 404 | all | read | 403 | 403 | 401 |
| Transfers | own / 404 | 403 (ADR 0021) | read | 403 | 403 | 401 |
| Deposits, reversals: request / approve (four eyes, ADR 0021) | 403 | request; approve only another's | read | 403 | 403 | 401 |
| Reconciliation, payment commands | 403 | yes | read | 403 | 403 | 401 |
| Holds (internal) | 403 | 403 | 403 | 403 | yes | 401 |
| Quotes, shipments, cancellations | own / 404 | all | read | read (assigned) | 403 | 401 |
| Tracking events | 403 | yes | 403 | assigned only (else 404) | 403 | 401 |
| Public tracking | yes | yes | yes | yes | yes | yes |

The full table, row by row, is in [ADR 0018](docs/adr/0018-object-level-authorisation.md).

## Phase 2: paying for a shipment

Booking a shipment reserves its freight on the customer's account; pickup takes it; a cancellation gives it back.
The two services share no database (ADR 0001), so the payment is a saga through a transactional outbox, made safe to
retry by idempotency keys (ADR 0012).

```mermaid
sequenceDiagram
    autonumber
    participant C as Client
    participant G as api-gateway
    participant L as logistics-service
    participant LDB as logistics-db
    participant B as banking-service
    C->>G: POST /api/v1/shipments (Idempotency-Key)
    G->>L: forward (X-Request-Id)
    L->>LDB: one transaction: shipment AWAITING_PAYMENT + AUTHORISE command
    L-->>C: 201 AWAITING_PAYMENT
    loop relay, every 500 ms, any instance (FOR UPDATE SKIP LOCKED)
        L->>B: POST /api/v1/holds (Idempotency-Key: shipment-<id>-authorise)
        alt hold accepted
            B-->>L: 201 hold (available balance drops)
            L->>LDB: shipment BOOKED
        else refused (insufficient funds, unknown account)
            B-->>L: 409 / 404 problem
            L->>LDB: shipment PAYMENT_FAILED, problem recorded, no retry
        else timeout, reset, 5xx: outcome unknown
            L->>LDB: retry later with the SAME key (banking replays a committed hold)
        end
    end
    Note over L,B: PICKED_UP (or a later scan) enqueues CAPTURE; cancelling a BOOKED shipment enqueues RELEASE
    L->>B: POST /api/v1/holds/{id}/capture (shipment-<id>-capture)
    B-->>L: 200: one CAPTURE entry, payer to FREIGHT_REVENUE
```

### What it guarantees, and how it is tested
- **Exactly one hold per shipment, whatever is lost.** `BankingFaultInjectionTest` runs the real banking-service
  image behind Toxiproxy: banking slower than the read timeout, banking down, the connection cut after banking
  committed, 503 while banking's database is paused, and the circuit breaker opening and closing. Each test ends by
  asking banking for the shipment's holds (exactly one) and its reconciliation (clean).
- **The customer never overdraws through holds**: `available = ledger balance - active holds`, enforced by a `CHECK`
  and by every debit. Concurrent capture and release of one hold resolve to exactly one (ADR 0011).
- **Banking owns FX.** A hold in another currency converts at banking's rate, locked on the hold and used by the
  capture through the `FX_POSITION` accounts. Quotes are priced in the tariff currency; any other figure is
  indicative and comes from banking.
- **Contracts on both sides.** banking's OpenAPI document is committed (`docs/api/banking-openapi.json`) and a test
  fails when the served one drifts; logistics validates every banking stub against it (ADR 0014).
- **Resilience** (ADR 0013): 500 ms connect, 2 s read, 2 in-call retries only for unknown outcomes inside a 5 s budget,
  a circuit breaker and bulkheads, then durable retries with backoff and parking for an operator.
- **The edge** (ADR 0015): internal paths answer 404, 15 s response timeout, 1 MB bodies, GET-only retries,
  `X-Request-Id` on every request and in every service's logs, and RFC 9457 problems for the gateway's own errors.

### Example: book, get paid, pick up

```bash
# Book: 201 AWAITING_PAYMENT; the relay authorises a hold a moment later
curl -s -X POST https://127.0.0.1:8080/api/v1/shipments -H "Content-Type: application/json" \
  -H "Idempotency-Key: book-42" -d '{"quoteId":"<quote id>","payerAccountNumber":"<EUR account>", ...}'

curl -s https://127.0.0.1:8080/api/v1/shipments/<id>
```

```json
{
  "status": "BOOKED",
  "payment": {
    "status": "AUTHORISED",
    "holdId": "01a1c913-fe17-7bc2-8c0a-10083c143d55",
    "amount": 524.75,
    "currency": "EUR",
    "failureType": null,
    "failureDetail": null
  }
}
```

```bash
# The payer's account: ledger balance unchanged, available balance reduced by the hold
curl -s https://127.0.0.1:8080/api/v1/accounts/<EUR account>
# {"ledgerBalance": 5000.00, "availableBalance": 4475.25, ...}

# A missed pickup scan: the departure skips two milestones, is applied, and triggers the capture
curl -s -X POST https://127.0.0.1:8080/api/v1/shipments/<id>/tracking-events -H "Content-Type: application/json" \
  -d '{"carrierEventId":"VSL-1","eventType":"DEPARTED","targetStatus":"IN_TRANSIT","location":"NAWVB",
       "description":"Vessel departed","occurredAt":"2026-04-21T06:00:00Z"}'
# {"outcome":"APPLIED","skippedStatuses":["PICKED_UP","AT_ORIGIN_PORT"], ...}  then payment.status CAPTURED

# Internal endpoints are not reachable at the edge
curl -s -X POST https://127.0.0.1:8080/api/v1/holds
# 404 {"type":"https://freightflow.dev/problems/not-found", ...}
```

The full walkthrough is `scripts/smoke_test.sh` (49 calls, run in CI against the default stack).

## Engineering highlights (Phase 1)

- **Append-only double-entry ledger ([ADR 0004](docs/adr/0004-double-entry-append-only-ledger.md))**: Every balance change is recorded as a balanced journal entry (`SUM(postings) = 0` per currency) enforced by a `DEFERRABLE INITIALLY DEFERRED` PostgreSQL constraint trigger (`trg_verify_journal_entry_balanced`). `BEFORE UPDATE OR DELETE` triggers block in-place mutations on `journal_entries` and `postings`; corrections happen only via one-time compensating `REVERSAL` entries.
- **Deadlock-free concurrent transfers ([ADR 0005](docs/adr/0005-transfer-concurrency-strategy.md))**: Participating accounts are locked in ascending UUIDv7 order (`SELECT ... WHERE id IN (:ids) ORDER BY id ASC FOR UPDATE`) after evicting pre-lock JPA 1st-level cache snapshots. Verified under 200 concurrent drains on 1 account, 100 concurrent `A -> B` / `B -> A` pairs (0 `40P01` deadlocks), and 20 concurrent identical `Idempotency-Key` requests.
- **Transactional idempotency keys ([ADR 0006](docs/adr/0006-idempotency-keys.md))**: Implements `draft-ietf-httpapi-idempotency-key-header-08` using `pg_advisory_xact_lock(hashtext(scope), hashtext(key))` and canonical SHA-256 request hashes stored in the same ACID transaction (`422` on payload mismatch, `409` + `Retry-After: 1` when in flight, `Idempotent-Replayed: true` on replay).
- **Exact decimal money, CMA peg & 4-posting FX transfers ([ADR 0007](docs/adr/0007-money-rounding-and-fx-quotes.md))**: `NUMERIC(19,4)` amounts, `NUMERIC(19,8)` FX rates, `RoundingMode.HALF_EVEN` to ISO 4217 minor units, 1:1 `NAD`/`ZAR` Common Monetary Area peg, and locked FX quotes (`POST /api/v1/fx-quotes`) settled via 4 postings through `FX_POSITION` accounts so every currency balances to zero.
- **Industry chargeable weight & Incoterms 2020 ([ADR 0008](docs/adr/0008-freight-quotes-and-chargeable-weight.md))**: `AIR` volumetric weight ($\text{cm}^3 / 6000$, IATA Resolution 502) and `SEA_LCL` revenue ton ($\max(\text{t}, \text{m}^3)$ W/M) with immutable tariff snapshotting and `EXW`/`FCA`/`DAP`/`DDP` responsibility allocation.
- **Explicit shipment state machine, out-of-order tracking & `ETag`/`If-Match` ([ADR 0009](docs/adr/0009-shipment-state-machine-and-tracking.md))**: Crockford Base32 tracking numbers (`FF-<8 chars>-<check>`) with ISO 7064 MOD 37-2 check character; late/out-of-order carrier scans (`occurredAt < latestEventAt`) are recorded in history with `appliedToStatus = false` without reverting shipment status; public tracking converts timestamps into each location's IANA time zone (`Africa/Windhoek`, `Europe/Berlin`) and strips customer PII.
- **Keyset pagination verified with `EXPLAIN (ANALYZE, BUFFERS)`**: Statement pagination reads 4 buffer pages in `0.110 ms` at `90,688` postings; shipment listing reads 7 buffer pages in `0.163 ms` at `20,000` shipments.
- **RFC 9457 Problem Details everywhere**: Every validation and domain error returns `application/problem+json` with a stable `type` URI documented in [`docs/problems.md`](docs/problems.md).

## Tech stack

| Area | Technology |
| --- | --- |
| Language, framework | Java 21, Spring Boot 4.2 |
| Edge | Spring Cloud Gateway 5 (WebFlux) |
| Persistence | PostgreSQL 17, Spring Data JPA, Flyway |
| Messaging | Apache Kafka 4 in KRaft mode (Phase 4) |
| API docs | springdoc-openapi, Swagger UI (`/docs/banking/swagger-ui.html`, `/docs/logistics/swagger-ui.html`) |
| Tests | JUnit 5, Mockito, Testcontainers, JaCoCo (`>= 80%` line / `>= 70%` branch gate), k6 |
| Delivery | Docker multi-stage layered images, Docker Compose, GitHub Actions |
| Supply chain | gitleaks, Trivy image scan, SPDX SBOM, Dependabot |

## Quickstart

Needs Docker and JDK 21 (only for running tests outside Docker). No local Maven: every service has a wrapper.

```bash
cp .env.example .env              # non-secret settings
python scripts/generate_secrets.py   # every password and client secret, into the git-ignored secrets/
docker compose up -d --build --wait
export CURL_HOME="$(python scripts/internal_ca.py --curl-home)"   # curl trusts the stack's CA (below)
curl https://127.0.0.1:8085/actuator/health   # the gateway's management port, same TLS
./scripts/seed_demo.sh            # as the personas: accounts, FX transfer and a shipment
./scripts/smoke_test.sh           # the whole flow as every persona, refusals included
docker compose --profile debug up -d   # optional: publish services and databases on 127.0.0.1 for local tools
```

The gateway takes HTTPS only, with a certificate from the stack's internal CA (ADR 0039). curl trusts that root with
`export CURL_HOME="$(python scripts/internal_ca.py --curl-home)"`, which copies it out of the running stack into
`.tls/ca.pem` and writes a `.curlrc` beside it (on Windows too, where curl ignores `CURL_CA_BUNDLE`); a browser needs
that file imported as a trusted root, or shows a warning.

Interactive OpenAPI docs through the gateway:
- **Banking API**: `https://127.0.0.1:8080/docs/banking/swagger-ui.html`
- **Logistics API**: `https://127.0.0.1:8080/docs/logistics/swagger-ui.html`
- **Full curl walkthrough**: [`docs/smoke-test.md`](docs/smoke-test.md)

The default stack includes Kafka, with a SCRAM user per service and ACLs (ADR 0022). Measured with `docker stats`
after the smoke test, on the benchmark laptop's Docker Desktop VM (3.695 GiB): 2284 MiB in total, so about 1.4 GiB
free. Keycloak 516 MiB, logistics 494 MiB, banking 391 MiB, Kafka 365 MiB, gateway 306 MiB, the three Postgres
databases 198 MiB together, Redis 15 MiB. Kafka's heap is capped at 512 MB; nothing else was trimmed.

## Phase 1 API examples (via `:8080`)

Every call below needs `-H "Authorization: Bearer $(scripts/token.sh <persona>)"` since Phase 3: an operator opens
accounts (`{"currency":"NAD","organizationId":"<organisation id>"}`) and deposits; a customer quotes, transfers and
books. The examples show the bodies; [`docs/smoke-test.md`](docs/smoke-test.md) has the full, authenticated walkthrough.

### 1. Open an account, deposit funds & execute a cross-currency FX transfer

```bash
# Open a NAD exporter account (ISO 7064 MOD 97-10 check digits)
curl -s -X POST https://127.0.0.1:8080/api/v1/accounts \
  -H "Authorization: Bearer $(scripts/token.sh operator)" -H "Content-Type: application/json" \
  -d '{"currency":"NAD","organizationId":"0193a0e0-0000-7000-8000-00000000a001"}'
```

```json
{
  "id": "01a1ba5f-f074-7e31-a07e-7fb5fead5078",
  "accountNumber": "FF20NAD000001401",
  "ownerOrganizationId": "0193a0e0-0000-7000-8000-00000000a001",
  "type": "CUSTOMER",
  "currency": "NAD",
  "status": "ACTIVE",
  "balance": 0.00
}
```

```bash
# Lock a 5-minute FX quote (50,000.00 NAD -> EUR)
curl -s -X POST https://127.0.0.1:8080/api/v1/fx-quotes \
  -H "Content-Type: application/json" \
  -d '{"sellCurrency":"NAD","buyCurrency":"EUR","sellAmount":50000.00}'
```

```json
{
  "id": "01a1ba60-0961-7a53-8519-ec54986c624b",
  "sellCurrency": "NAD",
  "buyCurrency": "EUR",
  "sellAmount": 50000.00,
  "buyAmount": 2487.50,
  "midRate": 0.05000000,
  "spread": 0.005000,
  "rate": 0.04975000,
  "consumed": false
}
```

### 2. Quote ocean freight (`NAWVB -> DEHAM`), book a shipment & track across time zones

```bash
# Quote 2 pallets of frozen hake (120x100x150 cm, 500 kg each -> 3.6000 CBM / 1.0 t -> 3.6 WM_TON)
curl -s -X POST https://127.0.0.1:8080/api/v1/quotes \
  -H "Content-Type: application/json" \
  -d '{
    "origin": "NAWVB",
    "destination": "DEHAM",
    "mode": "SEA_LCL",
    "incoterm": "FCA",
    "payerRole": "CONSIGNEE",
    "packages": [{"lengthCm":120,"widthCm":100,"heightCm":150,"weightKg":500,"quantity":2,"description":"Frozen hake fillets"}]
  }'
```

```json
{
  "id": "01a1ba60-1fc7-711b-b006-c4e7c35d8af5",
  "origin": "NAWVB",
  "destination": "DEHAM",
  "mode": "SEA_LCL",
  "incoterm": "FCA",
  "payerRole": "CONSIGNEE",
  "billingUnit": "WM_TON",
  "actualWeightKg": 1000.000,
  "volumeCbm": 3.6000,
  "chargeableWeightKg": 3600.000,
  "chargeableUnits": 3.6000,
  "currency": "EUR",
  "baseFreightCharge": 342.00,
  "fuelSurcharge": 42.75,
  "destinationHandlingCharge": 85.00,
  "importClearanceCharge": 55.00,
  "totalAmount": 524.75
}
```

```bash
# Public tracking by Crockford Base32 tracking number (local IANA time zones, zero customer PII)
curl -s https://127.0.0.1:8080/api/v1/shipments/track/FF-00010000-6
```

## Benchmarks

Measured on an Intel Core i5-1135G7 laptop (4 cores / 8 threads), Windows 11 10.0.26300, Docker Desktop on WSL 2
(8 CPUs, 3.7 GiB), with the host at about 90% CPU from other applications, PostgreSQL 17, Temurin 21, HikariCP pool 32.
Every run ends with a balanced ledger reconciliation. The reports hold the method, every round and the caveats.

| Report | Question | Result |
| --- | --- | --- |
| [Transfer contention](docs/benchmarks/transfer-contention.md) | `pessimistic` vs `conditional-update` transfers (ADR 0005) | Ranges overlap in every workload on this machine; `pessimistic` stays the default because one ordered lock covers every entry shape, FX included |
| [Hot system accounts](docs/benchmarks/hot-accounts.md) | `locked` vs `unlocked` vs `sharded` system postings (ADR 0010) | Deposits at 32 VUs: 6.0-10.7/s `locked`, 22.5-24.6/s `unlocked`, no overlap; `unlocked` is the default |
| [Payment flow](docs/benchmarks/payment-flow.md) | Time from booking to `BOOKED` through the relay (ADR 0012) | Parallel relay at 16 VUs: 11.5 booked/s, p99 5.2 s, up from 1.9/s and 26.3 s with the sequential relay |
| [System balance read](docs/benchmarks/hot-accounts.md#reading-an-unlocked-balance-at-a-million-postings-phase-3) | Reading an unlocked system balance at 1,000,000 postings (ADR 0010) | 175 ms median without a checkpoint, 0.48 ms with one |
| [Cold start](docs/benchmarks/cold-start.md) | First requests through the gateway after a restart, before and after the warm-up | First banking request 1.7-3.4 s before, 159-306 ms after; first quote 2.0-4.2 s before, 0.7-2.6 s after |

On a GitHub-hosted runner (Xeon 6975P-C, 4 vCPUs, 15.3 GiB; run 44744962828, Phase 4 code) each report now opens
with its hosted numbers: `conditional-update` ahead of `pessimistic` in every workload, `unlocked` deposits at 182.5/s
against 123.3/s `locked` at 32 VUs, 25.0 shipments booked/s at 16 VUs with p99 0.79 s to `BOOKED`, and a 0.30 ms
checkpointed balance read. Phase 4 adds [Events](docs/benchmarks/events.md): booking to the customer's German email
p50 368 ms, p95 618 ms, p99 658 ms at 2 bookings/s; outbox lag p95 at most 224 ms; a 30 s broker outage under load
drained 7.7 s after the restart, with every email delivered. Debezium reading the same outbox: p50 53 ms against the relay's 106 ms at a 50 ms poll,
507 ms on its 500 ms default.

The table above is laptop numbers. `.github/workflows/benchmarks.yml` runs the same workloads on a GitHub-hosted runner and
records its CPU and memory; its results lead the reports once it has run.

## Running the tests

```bash
cd banking-service && ./mvnw verify       # banking-service: 268 tests (unit, Testcontainers, concurrency, contract, authorisation matrix)
cd logistics-service && ./mvnw verify     # logistics-service: 264 tests (unit, Testcontainers, contract, Toxiproxy faults, real Keycloak, authorisation matrix)
cd api-gateway && ./mvnw verify           # api-gateway: 58 tests (edge policy, JWT validation, issuer outage, rate limits)
```

Integration tests start their own PostgreSQL 17 in Testcontainers, so Docker must be running. The logistics fault-injection tests also run the `freightflow-banking-service` image, so build it first (`docker compose build banking-service`), and start a real Keycloak; on a 3.7 GiB Docker VM stop the compose stack while they run. Every service enforces a JaCoCo coverage gate (`>= 80%` line, `>= 70%` branch).

## Roadmap

| Phase | Scope | Status |
| --- | --- | --- |
| 0 | Scaffold: standalone services, compose, CI with scans and SBOMs, first ADRs | Done |
| 1 | Ledger and shipments core: double-entry ledger, idempotent transfers, FX quotes, freight quotes, shipment state machine | Done |
| 2 | Settlement across services: holds, payment saga, resilient HTTP client, contract and fault-injection tests, edge policy | Done |
| 3 | Security: Keycloak with organisations, token relay validated in every service, object-level authorisation, service-to-service credentials, caller-scoped idempotency, audit actors, threat model | Done |
| 4 | Events: transactional outbox, Kafka with SCRAM and ACLs, JSON Schema contracts, notification service in German and English, retry and dead-letter topics, four-eyes approvals | Done |
| 5 | Observability: OpenTelemetry traces, metrics and logs, Grafana dashboards, SLOs and alerts | Done |
| 6 | Real-world data: ECB reference rates, duties and import VAT with the EPA preference, DCSA carrier tracking, UN/LOCODE | Done |
| 7 | Hardening: TLS and mTLS, least privilege, bounded inputs, signed supply chain, invariant auditor, point-in-time recovery, load, soak and chaos | Done |
| 8 | Cloud deployment: OpenTofu on AWS in three zones, EKS, Multi-AZ RDS, Strimzi Kafka, Valkey, Argo CD, signed-image admission, Secrets Manager, locked cross-region backups, OIDC CI/CD | Done, cloud sessions pending: the infrastructure is validated and scanned in CI (its plan needs the AWS account), the charts run on kind on every pull request ([report](docs/phase-8-report.md)) |

## Repository layout

```
api-gateway/            Spring Cloud Gateway (:8080)
banking-service/        accounts, double-entry ledger, transfers, FX quotes (:8081)
logistics-service/      freight quotes, shipments, tracking events (:8082)
notification-service/   event consumer (:8083, Phase 4)
benchmarks/             k6 scripts and the Python harness for the transfer, hot-account and payment benchmarks
scripts/seed_demo.sh    end-to-end demo data seeder through the gateway
scripts/smoke_test.sh   end-to-end smoke test, stops at the first unexpected status
scripts/token.sh        a real token for a demo persona (ADR 0016)
scripts/generate_secrets.py  every secret, into the git-ignored secrets/ (ADR 0019)
docs/adr/               architecture decision records (0001-0065)
docs/deployment.md      from an empty AWS account to a running system, and back (Phase 8)
infra/aws/              OpenTofu: the bootstrap (state, CI roles), modules, environments (Phase 8)
deploy/                 Helm charts, Argo CD's applications, environments' values, the kind tests (Phase 8)
docs/threat-model.md    STRIDE per trust boundary, threats mapped to controls and tests
infra/keycloak/         the Keycloak image and the freightflow realm (ADR 0016)
docs/api/               banking's committed OpenAPI contract (ADR 0014)
docs/benchmarks/        measured benchmark reports
docs/problems.md        RFC 9457 Problem Details type URI registry
docs/smoke-test.md      end-to-end gateway curl walkthrough
.github/                CI and Dependabot
```

## Engineering conventions

The reasons behind the big decisions are in [docs/adr](docs/adr/README.md).

Built by Parata Kativa.
