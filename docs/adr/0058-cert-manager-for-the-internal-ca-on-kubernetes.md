# 58. cert-manager for the internal CA on Kubernetes

Date: 2026-12-03 · Status: Accepted · Phase 8, section 2 · Keeps ADRs 0039 (internal TLS) and 0040 (mutual TLS)

## Context
On compose every connection inside the stack takes TLS from an internal CA: smallstep's `ca`, and `cert-agent`, which
issues each container a 24 h certificate under its compose name and renews it live (ADR 0039). The services take
mutual TLS from an allow-list of callers (ADR 0040). On Kubernetes the same names and the same trust must hold, with
something that is native to the cluster and survives a pod moving to another node.

## Sources, checked 2026-12-03
- cert-manager v1.21.3 (2026-10-23), chart from `oci://quay.io/jetstack/charts/cert-manager`; `Certificate` fields
  `privateKey.rotationPolicy`, `privateKey.encoding` (PKCS1 or PKCS8), `duration`, `renewBefore`; the `CA` issuer
  signs with a key pair held in a Secret, and the issued Secret carries `ca.crt`.
- Apache Kafka 4.3.1 documentation, `ssl.keystore.type=PEM`: the private key must be PKCS#8. Measured on kind: with
  cert-manager's default ECDSA encoding (SEC1, `BEGIN EC PRIVATE KEY`) the brokers exited at start; with PKCS8 they
  started.

## Decision
- **cert-manager replaces `ca` and `cert-agent` in the cluster.** A self-signed ClusterIssuer makes the root once (in
  the `cert-manager` namespace, ten years); a CA ClusterIssuer, `freightflow-internal`, signs everything else with it.
  The root's key stays in that namespace's Secret; workloads mount only their own Secret, which holds their
  certificate, key and the root (`ca.crt`), at the paths compose uses (`/tls/cert.pem`, `/tls/key.pem`,
  `/tls/ca.pem`), so no service knows which CA it runs under.
- **The same certificates as compose**: ECDSA P-256, 24 h, renewed 8 h before expiry with a new key every time
  (`rotationPolicy: Always`), names as the Service names (short, `.<namespace>.svc`, `localhost`), `server auth` for
  servers and both usages for the services, which are also clients in mutual TLS. The services reload their
  bundles on change (`reload-on-update`), as they do from `cert-agent`'s renewals.
- **Kafka's listener key in PKCS#8** (`encoding: PKCS8`), which Kafka's PEM keystore requires.
- **cert-manager runs with two replicas of each part** on AWS and a PodDisruptionBudget, so a node drain never leaves
  renewals stopped; certificates already issued keep working for up to a day without it.

## Consequences
- Host scripts trust the cluster's root through `scripts/internal_ca.py`, which reads it from the CA Secret when
  `FREIGHTFLOW_TARGET=kubernetes`.
- The root is not rotated by this setup; its rotation (a second root trusted beside the first, then a switch) is a
  runbook step, as on compose.
- On AWS the public edge uses ACM's certificate at the load balancer (ADR 0057); cert-manager issues internal
  certificates only.
