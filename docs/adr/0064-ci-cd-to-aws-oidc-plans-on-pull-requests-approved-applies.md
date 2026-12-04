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
- **OIDC, three roles** (`infra/aws/bootstrap`): `freightflow-ci-plan` for pull requests (`ReadOnlyAccess`, plus the
  state's objects and key, and no secret value: see the next point);
  `freightflow-ci-apply` only from a job bound to the `staging` environment (power user, IAM only on its own
  `freightflow-*` roles, never on the CI roles); `freightflow-ci-verify` only from `staging-verify`, reading the
  realm's demo logins and nothing else. Fork pull requests get no AWS at all.
- **No generated secret in the state.** Every password OpenTofu generates (the database roles', the realm's, the
  Valkey user's) is an ephemeral `random_password` (random provider 3.9.1) written through write-only arguments:
  `secret_string_wo` with `secret_string_wo_version` on the Secrets Manager versions, and `passwords_wo` with
  `passwords_wo_version` on the ElastiCache user (AWS provider 6.74.0; OpenTofu supports write-only arguments from
  1.11, and 1.13.11 is pinned). Raising `password_version` rotates them at the next apply. A refresh of such a version
  calls `ListSecretVersionIds`, not `GetSecretValue` (the provider at v6.74.0 reads the value only when
  `has_secret_string_wo` is false), and `ReadOnlyAccess` (v192) already allows `secretsmanager:List*` and
  `elasticache:Describe*`, so the plan role needs no secret permission at all. `scripts/check_plan_secrets.py` fails a
  pull request whose code has a managed `random_password` or `random_string`, and a plan whose prior or planned
  state holds one, or a value in `secret_string`, `secret_binary`, `passwords` or `password`.
- **Dependabot's pull requests get no plan.** GitHub documents that Dependabot-triggered runs are treated like forks,
  with a read-only token that the workflow's `permissions` may raise; it does not say whether `id-token: write` is
  then honoured, nor whether `vars` reach them. Taken as possible, so the plan job's condition excludes
  `dependabot[bot]`: an update's new provider or action never runs with AWS credentials before the owner has read it.
  A custom OIDC subject including `job_workflow_ref` was considered and not taken: on a pull request it names the pull
  request's own workflow file, so it would not stop a workflow that edits itself, while costing a repository setting
  outside git.
- **The bootstrap's state in its own bucket**: the first apply uses a local backend through a gitignored override;
  `tofu init -migrate-state` then moves it to `bootstrap/terraform.tfstate`. It holds no secret, so it has the bucket's
  KMS encryption and no OpenTofu encryption block (whose key the bootstrap itself creates).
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
