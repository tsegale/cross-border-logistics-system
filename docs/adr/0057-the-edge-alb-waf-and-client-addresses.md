# 57. The edge: a delegated zone, an ALB with WAF, and the client's address

Date: 2026-12-03 · Status: Accepted · Phase 8, section 1 · Amends ADR 0042 (bounded inputs) for the cloud

## Context
FreightFlow is public on a subdomain of the owner's domain `mrparata.codes`, whose DNS is at name.com. In front of the
gateway sits an AWS load balancer with a certificate and AWS WAF. Phase 7 left one gap at the edge: the carrier
webhooks' budget is per carrier and per source address, so a distributed flood can still spend one carrier's
budget. And behind a load balancer the gateway sees the balancer's address, which would put every client in one
per-source bucket.

## Sources, checked 2026-12-03
- ELB User Guide, security policies: `ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09` (TLS 1.3 and 1.2, post-quantum key
  exchange) is the recommended policy and the console's default; the API's default is still
  `ELBSecurityPolicy-2016-08`, which allows TLS 1.0, so the policy must be named.
- ELB User Guide, X-Forwarded headers: `routing.http.xff_header_processing.mode` defaults to `append`: the balancer
  appends the address it received the connection from as the last entry.
- ELB User Guide, mutual TLS: verify mode against a trust store, passing `X-Amzn-Mtls-Clientcert-*` headers to the
  target; passthrough mode forwards the chain unverified.
- AWS Price List API, eu-central-1: ALB 0.027 USD per hour and 0.008 per LCU-hour; WAF requests from 1.00 per
  million (by WCU tier); Secrets Manager 0.40 per secret-month.

## Decision
- **DNS: delegate `staging.freightflow.mrparata.codes`** (and `production.` later) to a Route 53 hosted zone. The owner
  adds its four NS records at name.com once; after that the certificate's validation records, the API's alias
  (`api.`) and Keycloak's (`auth.`) are code, kept by external-dns from the Ingresses. Adding each record by hand at
  name.com would make every rebuild a manual step. The zone has a CAA record allowing only Amazon to issue for it.
- **An Application Load Balancer**, created by the AWS Load Balancer Controller from the gateway's Ingress (and
  Keycloak's), in the public subnets, with an ACM certificate (ECDSA P-256, wildcard for the zone, DNS-validated) and
  `ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09`. It forwards over HTTPS to the gateway's pods (target type `ip`), so
  the hop inside the VPC is encrypted too. An NLB with TLS passthrough would keep the client's address without
  headers, but WAF cannot be attached to an NLB.
- **AWS WAF** on the ALB: AWS's IP reputation list, the common rule set (its 8 KB body rule set to count, since the
  gateway's own limits are 1 MB and 256 KB for webhooks, ADR 0042) and known bad inputs; a rate rule per source
  address over 5 minutes for everything (6,000) and a much lower one for the webhook path (300); logs to CloudWatch
  with the `Authorization` and `Cookie` headers redacted.
- **Carriers: a source allowlist** in WAF when a carrier publishes its addresses (`carrier_source_cidrs`), blocking
  the webhook path from anywhere else before it reaches the gateway. That closes Phase 7's gap for those carriers;
  the signature check (ADR 0037) stays the authentication either way. Mutual TLS for carriers is possible with the
  ALB's verify mode and is the next step for a carrier that supports client certificates; DCSA's notification
  standard authenticates with the signature, so none is assumed.
- **The client's address.** The gateway takes the client's address from `X-Forwarded-For` only when the TCP peer is
  in the VPC's public subnets (where the ALB's nodes are), and then only the last entry, the one the ALB appended.
  Anything a client put in the header itself is earlier in the list and ignored. A request reaching the gateway from
  anywhere else uses the TCP peer, as on the laptop. The per-source buckets (ADR 0042) therefore key on the real
  client, and a forged header cannot pick someone else's bucket.

## Consequences
- The first apply creates the zone and stops at the certificate's validation until the NS records exist at name.com
  (docs/deployment.md lists them from `tofu output name_servers`).
- WAF and the gateway both rate-limit: WAF per address (cheap, before the cluster), the gateway per caller and per
  carrier (ADR 0017, 0042). A WAF block is a 403 from the ALB, not a Problem Details response; its rule names are
  in the WAF logs and metrics, alerted in section 4.
- The gateway gains a trusted-proxy setting (the public subnets' CIDRs) with a test that a forged header from an
  untrusted peer is ignored.

## Implementation (2026-12-03)
The client's address is `ClientAddress` in the gateway, used for every per-source budget: the trusted peers are
`GATEWAY_TRUSTED_PROXIES` (staging: the three public /24s), only the last `X-Forwarded-For` entry is read, only as an IP
literal (a name is never looked up), and from any other peer the header is ignored. `ClientAddressTest` covers the
rules; `ForwardedSourceLimitsTest` shows, against Redis, that forwarded clients get separate budgets behind a trusted
proxy and that the header changes nothing without one. Staging's gateway admits connections only from those subnets.

## Revision (2026-12-04): the load balancer is OpenTofu's
The first implementation had the AWS Load Balancer Controller create the ALB from the gateway's Ingress and
external-dns publish its name. Section 4's alarms showed the cost of that: the ALB's CloudWatch dimension
(`app/<name>/<id>`) exists only after the controller has made it, so OpenTofu could not alarm on it; CloudWatch's
Metrics Insights alarms could select it by tag, but only after an account setting the documentation shows only in the
console, and their WHERE clause matches exact values only (CloudWatch User Guide, Metrics Insights, checked
2026-12-04). It also left the ALB outside Infracost and able to outlive a deleted cluster.

- **OpenTofu owns the edge** (`infra/aws/modules/edge/load-balancer.tf`): the ALB in the public subnets with its own
  security group (443 and 80 from anywhere, out only to the gateway's pods on 8080 and 8085), invalid header fields
  dropped, `X-Forwarded-For` appended to, idle timeout 60 s; the HTTPS listener with the named TLS policy and the
  zone's certificate; the HTTP listener redirecting to HTTPS; one target group of type `ip`, HTTPS to the pods, the
  health check on the management port's readiness, deregistration after 30 s; the web ACL association; and the
  `api.<zone>` alias record.
- **The cluster only binds**: a `TargetGroupBinding` (`deploy/charts/api-gateway/templates/target-group-binding.yaml`)
  keeps the gateway's ready pods registered in that target group; the controller (v3.7.1, its published policy
  verbatim, `infra/aws/modules/edge-controllers`) manages no security group rule and creates no load balancer.
- **external-dns is gone**, with its role: the one record is OpenTofu's.
- Trivy's AWS-0053 (an internet-facing load balancer) is accepted for this file in `.trivyignore.yaml`, with this
  reason.
