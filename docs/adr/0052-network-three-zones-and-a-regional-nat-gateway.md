# 52. Network: three zones, and a regional NAT gateway

Date: 2026-12-03 · Status: Accepted · Phase 8, section 1

## Context
The VPC spans three availability zones of eu-central-1. Only the load balancer is public; nodes, RDS, Redis and the
brokers sit in private subnets. Private workloads still reach out: image pulls (GHCR, quay.io, registry.k8s.io and
ECR), AWS APIs (STS for Pod Identity, Secrets Manager, KMS, CloudWatch, ELB, EC2 for Karpenter), and in production the
ECB, the Bank of Namibia and carriers. That egress goes through NAT, VPC endpoints, or both, and each has a monthly
price.

## Sources, checked 2026-12-03
- AWS Price List API, eu-central-1, on demand: NAT gateway 0.052 USD per hour and 0.052 per GB processed; regional NAT
  gateway 0.052 per "Regional NAT Gateway Hour" and 0.052 per GB; interface VPC endpoint 0.012 per hour (per endpoint
  per zone) and 0.01 per GB for the first PB; gateway endpoints (S3) have no charge.
- VPC User Guide, regional NAT gateways: "automatically expands across Availability Zones based on your workload
  presence", "No public subnets required", up to 60 minutes to expand to a new zone; private NAT not supported.
- EKS User Guide, private clusters: a cluster without outbound access needs interface endpoints for `ecr.api`,
  `ecr.dkr`, `ec2`, `elasticloadbalancing`, `logs`, `sts`, `eks-auth` (Pod Identity), `eks`, plus the S3 gateway
  endpoint; images from registries other than ECR need a mirror.

## Options, per month (730 h) at staging's traffic (a few GB of image pulls and API calls a day)
| Option | Fixed | Per GB | Zone lost |
| --- | ---: | ---: | --- |
| One zonal NAT gateway | 38 | 0.052 | the other two zones lose egress with it |
| A zonal NAT gateway per zone | 114 | 0.052 | each zone keeps its own |
| A regional NAT gateway | 38 to 114 (see below) | 0.052 | spans the zones it serves |
| No NAT: ten interface endpoints in three zones, ECR pull-through cache | 263 | 0.01 | each zone keeps its own; registries other than ECR only through the cache |

An interface endpoint pays for itself against NAT above (26.28 / (0.052 - 0.01)) = 626 GB a month through it.

## Decision
- **A regional NAT gateway** in automatic mode, and **the S3 gateway endpoint** (free; ECR's layers are served from
  S3, so most image bytes never touch NAT).
  - It removes the single NAT as a single point of failure without a public subnet and a gateway to manage per zone:
    public subnets hold the load balancer and nothing else, as section 1 asks.
  - The price list gives one hourly rate; the documentation read does not say whether an hour is counted per zone
    the gateway has expanded to. The estimate assumes the worst case, three zones (114 a month, the same as a zonal
    gateway per zone), and Cost Explorer's measured figure goes in docs/benchmarks/cloud-cost.md.
  - Its expansion to a new zone can take up to an hour. The node groups exist in all three zones from the start, so
    it expands once, at creation, not during a zone failure.
- **No interface endpoints in staging.** Ten of them cost more than every NAT option, and staging's traffic is two
  orders of magnitude below the 626 GB break-even per endpoint. Production adds `ecr.api` and `ecr.dkr`, and `logs`,
  when Cost Explorer shows their traffic past the break-even.
- **CIDRs**: 10.40.0.0/16 for staging (10.50.0.0/16 production); per zone a /20 private subnet (4,096 addresses; the
  VPC CNI gives each pod a VPC address) and a /24 public one. Tagged for the AWS Load Balancer Controller
  (`kubernetes.io/role/elb`, `kubernetes.io/role/internal-elb`) and Karpenter's discovery.
- **Flow logs** to CloudWatch Logs, rejected traffic only, 30 days.

## Consequences
- Egress has a fixed cost of 38 to 114 a month whatever the traffic, and every GB through NAT costs 0.052: the
  restore drill and image pulls are the big items, which the S3 endpoint mostly absorbs.
- Should the regional gateway turn out to bill one hour per zone, it costs what three zonal gateways cost and is
  still the simpler design.
