# 50. OpenTofu for infrastructure as code

Date: 2026-12-03 · Status: Accepted · Phase 8, section 1

## Context
Phase 8 runs FreightFlow on AWS from code (`infra/aws/`): a VPC, EKS, RDS, Kafka, Redis, Keycloak's database, the
edge and the backups, one root per environment. The two tools that read HCL and the AWS provider are HashiCorp's
Terraform and OpenTofu, the fork the Linux Foundation hosts since Terraform's licence changed.

## Sources, checked 2026-12-03
- Terraform's `LICENSE` on GitHub: Business Source License 1.1, licensor IBM, for "Terraform Version 1.6.0 or
  later"; the additional use grant allows production use that does not offer Terraform to third parties in
  competition with IBM's paid versions. Latest release v1.17.3 (2026-12-02).
- OpenTofu on GitHub: licence MPL-2.0; latest release v1.13.11 (2026-11-30). Release notes: state encryption in
  1.7.0, native S3 state locking (`use_lockfile`) in 1.10.0.
- opentofu.org, state encryption: encrypts state and plan files at rest with AES-GCM; a fresh data key per file,
  wrapped by a key provider (`aws_kms`, `pbkdf2` and others).
- opentofu.org, S3 backend: locking by conditional writes to the state bucket (`use_lockfile = true`) is the
  preferred mechanism; DynamoDB locking remains supported.
- hashicorp/terraform-provider-aws v6.74.0 (2026-11-23), served to OpenTofu by its registry under the same address.

## Decision: OpenTofu 1.13
- **Licence.** MPL-2.0 is an open-source licence with no field-of-use clause. The BSL's grant would cover this
  project today, but whether a use "competes" is IBM's to interpret, and a company that builds a platform on the tool
  takes that question on with it. Choosing the open licence costs nothing here.
- **Ecosystem.** The same HCL, the same AWS provider (`hashicorp/aws`), the same module conventions. tflint, Trivy's
  configuration scan and Infracost read the code without knowing which binary runs it. What is lost is HCP Terraform
  (remote runs, policy sets); state stays in S3 and plans run in GitHub Actions (section 3), so it is not needed.
- **State encryption.** The state holds resource attributes, some sensitive. The bucket is encrypted with KMS
  already; OpenTofu also encrypts the state itself with a KMS-wrapped key (`aws_kms`), so read access to the bucket
  alone does not reveal it.
- **Locking** with `use_lockfile` in the state bucket: no DynamoDB table to create, pay for and keep.

## Consequences
- `infra/aws/` pins `required_version = "~> 1.13"` and the AWS provider `~> 6.74`. CI and the laptop run the
  `ghcr.io/opentofu/opentofu` image by digest, so nothing is installed by hand.
- Moving to Terraform later is mechanical except for the state encryption: the state would be decrypted with
  OpenTofu before the switch.
- Infracost is run on the HCL directly (`infracost breakdown --path`), which does not depend on the binary.
