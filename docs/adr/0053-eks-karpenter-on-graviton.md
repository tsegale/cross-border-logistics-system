# 53. EKS 1.37, Karpenter, Graviton nodes and Pod Identity

Date: 2026-12-03 · Status: Accepted · Phase 8, section 1

## Context
The services, Keycloak, the brokers (ADR on Kafka) and the platform's operators run on EKS in three zones. Nodes are
most of the bill, so the processor architecture and how nodes are chosen and scaled matter as much as the control
plane. Pods that call AWS (the load balancer controller, External Secrets, Karpenter, the OpenTelemetry collector,
the restore drill) need credentials that are never static keys.

## Sources, checked 2026-12-03
- EKS User Guide, Kubernetes versions: 1.37, 1.36, 1.35 and 1.34 in standard support; 1.37 released on EKS on
  2026-10-01, standard support until 2027-12-01.
- AWS Price List API, eu-central-1: the cluster 0.10 USD per hour (0.50 in extended support); on-demand Linux per
  hour m7g.large 0.0978 (Graviton3, 2 vCPU, 8 GiB) against m7i.large 0.1207 (Intel), m7g.xlarge 0.1955, c7g.xlarge
  0.1649, r7g.large 0.1292, t4g.large 0.0768; EKS Auto Mode adds 0.01174 per hour for an m7g.large (12 %) and
  0.02346 for an m7g.xlarge.
- GitHub: aws/karpenter-provider-aws v1.15.3 (2026-11-20).
- Docker Hub and quay.io: every base image the services and Keycloak build from (`eclipse-temurin:21-jre-alpine`,
  `maven:3.10.2-eclipse-temurin-21`, `quay.io/keycloak/keycloak:26.8.2`) is pinned by the digest of a multi-platform
  index that includes linux/arm64.
- EKS User Guide, private clusters: `eks-auth` is what Pod Identity calls.

## Decision
- **EKS 1.37**, the newest in standard support, upgraded a minor version at a time before standard support ends (the
  extended tier costs five times as much). Control plane logs (api, audit, authenticator) to CloudWatch, 30 days.
  The API endpoint is private and public: CI reaches it from GitHub's hosted runners, which have no fixed addresses
  to allow-list, so access is by IAM alone, through EKS access entries (no `aws-auth` ConfigMap).
- **Graviton (arm64) nodes**: 19 % cheaper than the Intel equivalent per instance-hour, and the JVM, PostgreSQL
  clients, Kafka and Keycloak all run on arm64. The service images become multi-platform (linux/amd64 and
  linux/arm64): the Maven stage runs once on the build platform (bytecode is the same), the runtime stage per
  platform, one index signed per image. CI builds both and runs the stack on both, using GitHub's hosted arm64
  runner for the arm64 leg.
- **Karpenter** for the workload nodes, on a small **managed node group** for itself:
  - The managed group: three m7g.large, one per zone, running Karpenter, CoreDNS and the operators that must exist
    before anything else can schedule. Fixed size, so the cluster can always run its own control loops.
  - Karpenter's `NodePool`: arm64, on-demand in staging and production (spot is a cost lever the owner can turn on
    for staging with one line), instance families c7g, m7g, r7g and newer, `.large` to `.2xlarge`, spread over the
    three zones, consolidation when underused, nodes replaced after 30 days.
  - Why not managed node groups with the Cluster Autoscaler: Karpenter picks the instance that fits the pending pods
    instead of scaling a fixed shape, and consolidates; HPA and KEDA scale-outs (section 2) land in seconds rather
    than through an Auto Scaling group.
  - Why not EKS Auto Mode: it runs Karpenter for us, at 12 % on top of every instance, for a component this project
    can run and upgrade itself.
- **EKS Pod Identity** for every pod that calls AWS: one IAM role per service account, associated with
  `aws_eks_pod_identity_association`, no annotations, no OIDC provider per cluster. Node roles carry only what the
  kubelet and the VPC CNI need. IMDS hop limit 1 on the nodes, so pods cannot borrow the node's role.
- **Add-ons** managed by EKS: VPC CNI (network policy enforcement on, which section 2's NetworkPolicies need),
  CoreDNS, kube-proxy, the Pod Identity agent and the EBS CSI driver (gp3, encrypted with the environment's key).

## Consequences
- Every image the cluster runs must exist for arm64; the third-party charts (Strimzi, Keycloak, Argo CD, cert-manager,
  External Secrets, Kyverno, KEDA, the collector) all publish multi-platform images, checked as each is added.
- The CI image job builds twice the platforms; the arm64 leg runs on a native arm64 runner, not under emulation.
- The managed group is a fixed cost of three m7g.large (214 a month) before any workload; it is also where the
  cluster survives a Karpenter failure.

## Implementation (2026-12-03)
Karpenter 1.15.3 runs on the system group (`freightflow.dev/pool: system`), synced by Argo CD before anything that
needs a workload node. `deploy/charts/freightflow-nodes` holds the `workloads` EC2NodeClass (EKS AL2023 pinned to
release v20261119, the cluster security group, the private subnets by `karpenter.sh/discovery`, IMDSv2 with hop
limit 1, gp3 encrypted with the environment's key) and NodePool (arm64, on-demand, c/m/r 7g and 8g, large to
2xlarge, three zones, consolidation after 5 minutes at most a tenth of the nodes at a time, 30-day expiry, a ceiling
of 64 vCPU and 256 GiB). The AMI release is bumped by a reviewed change, never `latest`.
