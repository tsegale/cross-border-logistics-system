# 59. Keycloak on Kubernetes: the Operator, two instances across zones

Date: 2026-12-03 · Status: Accepted · Phase 8, section 2 · Keeps ADR 0017 (identity)

## Context
On compose one Keycloak container imports the realm from `infra/keycloak/realm` and serves it through the gateway. In
the cloud it must survive the loss of a pod, a node or a zone without signing everyone out, run under the restricted
Pod Security profile, and import the same realm from the same file.

## Sources, checked 2026-12-03
- Keycloak 26.8.2 and the Keycloak Operator 26.8.2, installed from `keycloak/keycloak-k8s-resources`
  (`kubernetes/cluster-wide`, which sets the namespace and the role bindings' subjects); CRDs `Keycloak` and
  `KeycloakRealmImport`, API `k8s.keycloak.org/v2beta1`.
- Keycloak server guide "Configuring distributed caches" (26.8.2): user and client sessions are persisted in the
  database and cached in distributed caches (two owners); the default transport stack is `jdbc-ping`, which discovers
  members through the configured database; the Operator sets the cache's machine name from the Kubernetes node, and
  topology spread constraints are recommended so replicas land on distinct nodes; data transmission on port 7800.
- Measured on kind (the charts' CI job): with `startOptimized: true` and a read-only root filesystem, the realm import
  Job failed while it tried to rebuild; keeping the build options (`KC_DB`, health, metrics) in the image's
  environment made the start optimized and the import succeed.

## Decision
- **The Keycloak Operator, not a hand-made Deployment.** It owns the StatefulSet, the discovery and the realm import,
  and upgrades them together with Keycloak's version.
- **`infra/keycloak`'s optimized image**, published and promoted by digest like the services' (ADRs 0043, 0060), started
  optimized: no build at start, so the root filesystem stays read-only; data and `/tmp` are memory volumes.
- **Two instances on AWS, one per zone** (topology spread over `topology.kubernetes.io/zone`, `DoNotSchedule`), both on
  the same RDS database (ADR 0051), discovering each other through it (`jdbc-ping`, no extra Service or DNS rule).
  Sessions are in the database and in caches with two owners: the loss of one pod or one zone leaves the other serving
  and nobody signed out. kind runs one.
- **The realm from the same file as compose**: `scripts/keycloak_realm_import.py` turns `infra/keycloak/realm` into a
  `KeycloakRealmImport` whose placeholders are filled from the `keycloak-realm` Secret (External Secrets on AWS); CI
  fails when the two disagree.
- **Behind the gateway**, as on compose: one public host, X-Forwarded headers from the gateway only (`proxy.headers:
  xforwarded`), the issuer the gateway's public address. A NetworkPolicy admits the gateway and the services on 8443
  and the instances to each other, and lets Keycloak reach only DNS, its database and the API server.

## Consequences
- A Keycloak upgrade is a new image digest plus the Operator's version in `deploy/argocd/<env>/apps`; the Operator
  rolls the instances one at a time.
- `jdbc-ping` puts membership in the database: two clusters sharing one database would merge, which one database per
  environment rules out.
