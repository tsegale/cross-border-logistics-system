# 64. CI/CD to AWS: OIDC, plans on pull requests, approved applies, a check after each deploy

Date: 2026-12-04 · Status: Accepted · Phase 8, section 3 · Builds on ADRs 0050 (OpenTofu), 0060 (GitOps)

## Context
The AWS environments are code (section 1) and the cluster follows git (section 2). What reaches AWS must be reviewed
the same way: a change shows its plan, its cost and its security findings before it merges, nothing is applied
without the owner's approval, and every deploy is checked from the outside afterwards. No long-lived AWS key may sit
in GitHub.

## Sources, checked 2026-12-04
- GitHub Docs, "Configuring OpenID Connect in Amazon Web Services": the token's `sub` is `repo:<owner>/<repo>:pull_request`
  for a pull request and `repo:<owner>/<repo>:environment:<name>` for a job bound to an environment; `aud` is
  `sts.amazonaws.com` with `aws-actions/configure-aws-credentials` (v6.3.2 here).
- GitHub Docs, environments: required reviewers hold a job until approved; deployment branch rules limit which refs
  may run in it.
- tflint v0.66.0 with tflint-ruleset-aws v0.50.0; Trivy v0.76.1 (config scanning of Terraform and Kubernetes
  manifests, `.trivyignore.yaml` with per-path exceptions); Infracost v0.10.54 (`breakdown`, `diff --compare-to`,
  `output --format github-comment`).

## Decision
- **OIDC, three roles** (`infra/aws/bootstrap`): `freightflow-ci-plan` for pull requests (read-only, plus the state's
  lock and key, and the FreightFlow secrets a plan's refresh reads, which the state it decrypts holds anyway);
  `freightflow-ci-apply` only from a job bound to the `staging` environment (power user, IAM only on its own
  `freightflow-*` roles, never on the CI roles); `freightflow-ci-verify` only from `staging-verify`, reading the
  realm's demo logins and nothing else. Fork pull requests get no AWS at all.
- **Every pull request that touches infrastructure or deployment** (`.github/workflows/infra.yml`): `tofu fmt`,
  `validate` of each root with its lock file, tflint with the AWS ruleset; Trivy on the OpenTofu and on staging's
  rendered manifests, failing on HIGH or CRITICAL, with three reviewed exceptions, each with its reason and path; the
  Infracost difference against the base branch as one updated comment; and the plan, as a comment.
- **Apply only from main, approved**: the apply job is bound to `staging` (required reviewer: the owner); it plans and
  applies exactly that plan, then writes the environment's `aws.yaml` from the outputs as an artifact, which reaches
  git through a reviewed commit like any other change.
- **After every deploy** (`.github/workflows/staging.yml`: a push to staging's files, a successful apply, or on
  demand): the smoke test and the invariant audit through the public edge (`FREIGHTFLOW_TARGET=remote`). What needs a
  container inside the stack (Mailpit, an event replay, the carrier simulator, the broker) is skipped and printed as
  skipped; it is proven on compose and kind on every pull request.
- **Found on the way, fixed before any apply**: tflint's AWS ruleset refused the WAF web ACL's description (an
  apostrophe is outside AWS's pattern); the same character in a security group's and an IP set's descriptions would
  have failed the first apply too.

## Consequences
- The owner sets three role ARNs, the state bucket, the variables and two secrets once (docs/deployment.md); until
  then the AWS jobs skip with a notice and everything else runs.
- Each deploy's smoke test adds demo data to staging (accounts, transfers, bookings), which is what staging is for.
- Cost and security findings are visible in the pull request, so a change that doubles the bill or opens a port is
  seen before it merges, not after the invoice.
