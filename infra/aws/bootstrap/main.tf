# The few things every other root needs before it can run (ADR 0050, docs/deployment.md): the state bucket and its
# KMS key, and the roles GitHub Actions assumes through OIDC (Phase 8, section 3). Applied by a person, with their own
# short-lived credentials. The first apply has no bucket to keep its state in yet: it runs against a local backend
# (bootstrap_override.tf, gitignored), then its state moves into the bucket it made, under bootstrap/ (docs/deployment.md).

terraform {
  required_version = "~> 1.13"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.74"
    }
  }

  # In the bucket this root creates, beside the environments', locked by a lock file; the bucket's name contains the
  # account id, so it is given at init (backend.hcl). No OpenTofu encryption block, unlike the environments': this
  # state holds no secret (a bucket, a key, IAM roles, the OIDC provider), the bucket encrypts it with the state key at
  # rest, and the key it would need is one this root creates, which a first apply cannot use yet.
  backend "s3" {
    key          = "bootstrap/terraform.tfstate"
    region       = "eu-central-1"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      environment = "shared"
      service     = "terraform-state"
      owner       = var.owner
      managed-by  = "opentofu"
    }
  }
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id   = data.aws_caller_identity.current.account_id
  state_bucket = "freightflow-tfstate-${local.account_id}-${var.region}"
  repository   = "${var.github_owner}/${var.github_repository}"
}

# --- State: one bucket, versioned, encrypted with a key of its own, reachable over TLS only -------------------------

resource "aws_kms_key" "state" {
  description             = "FreightFlow OpenTofu state: the bucket's encryption and the state's own (ADR 0050)"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_alias" "state" {
  name          = "alias/freightflow-tfstate"
  target_key_id = aws_kms_key.state.key_id
}

resource "aws_s3_bucket" "state" {
  bucket = local.state_bucket
}

resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.state.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    id     = "old-state-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 90
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

data "aws_iam_policy_document" "state_bucket" {
  statement {
    sid       = "TlsOnly"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = data.aws_iam_policy_document.state_bucket.json
}

# --- GitHub Actions through OIDC: no access keys anywhere (Phase 8, section 3) --------------------------------------

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

# Plans on pull requests: read everything, write only the state lock.
data "aws_iam_policy_document" "plan_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${local.repository}:pull_request"]
    }
  }
}

resource "aws_iam_role" "plan" {
  name                 = "freightflow-ci-plan"
  description          = "OpenTofu plan on pull requests to ${local.repository}"
  assume_role_policy   = data.aws_iam_policy_document.plan_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "plan_read_only" {
  role       = aws_iam_role.plan.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/ReadOnlyAccess"
}

data "aws_iam_policy_document" "state_access" {
  statement {
    sid       = "StateObjects"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.state.arn}/*"]
  }
  statement {
    sid       = "StateBucket"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.state.arn]
  }
  statement {
    sid       = "StateKey"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey", "kms:DescribeKey"]
    resources = [aws_kms_key.state.arn]
  }
}

resource "aws_iam_role_policy" "plan_state" {
  name   = "state"
  role   = aws_iam_role.plan.id
  policy = data.aws_iam_policy_document.state_access.json
}

# Applies from main, only through a GitHub environment that needs the owner's approval (environment:<name> in the
# token's subject, which GitHub sets only for a job bound to that environment).
data "aws_iam_policy_document" "apply_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [for environment in var.apply_environments : "repo:${local.repository}:environment:${environment}"]
    }
  }
}

resource "aws_iam_role" "apply" {
  name               = "freightflow-ci-apply"
  description        = "OpenTofu apply from main of ${local.repository}, behind an approved GitHub environment"
  assume_role_policy = data.aws_iam_policy_document.apply_trust.json
  # A session's bring-up (EKS, Multi-AZ RDS, then every application) can take longer than an hour (ADR 0066).
  max_session_duration = 10800
}

# Everything but IAM, and IAM only on FreightFlow's own roles and policies: the apply role cannot change who else
# may do what in the account (docs/threat-model.md, the cloud boundary).
resource "aws_iam_role_policy_attachment" "apply_power_user" {
  role       = aws_iam_role.apply.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/PowerUserAccess"
}

data "aws_iam_policy_document" "apply_iam" {
  statement {
    sid     = "OwnIam"
    actions = ["iam:*"]
    resources = [
      "arn:${data.aws_partition.current.partition}:iam::${local.account_id}:role/freightflow-*",
      "arn:${data.aws_partition.current.partition}:iam::${local.account_id}:policy/freightflow-*",
      "arn:${data.aws_partition.current.partition}:iam::${local.account_id}:instance-profile/freightflow-*",
      "arn:${data.aws_partition.current.partition}:iam::${local.account_id}:oidc-provider/oidc.eks.${var.region}.amazonaws.com/*",
    ]
  }
  statement {
    sid       = "ServiceLinkedRoles"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["arn:${data.aws_partition.current.partition}:iam::${local.account_id}:role/aws-service-role/*"]
  }
  statement {
    sid       = "ReadIam"
    actions   = ["iam:Get*", "iam:List*"]
    resources = ["*"]
  }
  statement {
    sid       = "NotTheCiRoles"
    effect    = "Deny"
    actions   = ["iam:*"]
    resources = [aws_iam_role.plan.arn, aws_iam_role.verify.arn, "arn:${data.aws_partition.current.partition}:iam::${local.account_id}:role/freightflow-ci-apply", "arn:${data.aws_partition.current.partition}:iam::${local.account_id}:role/freightflow-ci-teardown"]
  }
  # The budget's hard stop (infra/aws/standing, ADR 0066) is out of CI's reach: neither its budget and action, nor the
  # stop policy and the role Budgets attaches it with, nor the standing root's or this root's state.
  statement {
    sid       = "NotTheBudgetsStop"
    effect    = "Deny"
    actions   = ["budgets:ModifyBudget", "budgets:DeleteBudget", "budgets:CreateBudgetAction", "budgets:UpdateBudgetAction", "budgets:DeleteBudgetAction", "budgets:ExecuteBudgetAction"]
    resources = ["*"]
  }
  statement {
    sid     = "NotTheStopsIam"
    effect  = "Deny"
    actions = ["iam:*"]
    resources = [
      "arn:${data.aws_partition.current.partition}:iam::${local.account_id}:role/freightflow-budget-*",
      "arn:${data.aws_partition.current.partition}:iam::${local.account_id}:policy/freightflow-budget-*",
    ]
  }
  statement {
    sid       = "NotTheStandingState"
    effect    = "Deny"
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.state.arn}/standing/*", "${aws_s3_bucket.state.arn}/bootstrap/*"]
  }
}

resource "aws_iam_role_policy" "apply_iam" {
  name   = "own-iam"
  role   = aws_iam_role.apply.id
  policy = data.aws_iam_policy_document.apply_iam.json
}

# Tears staging down (scripts/staging_teardown.sh): from the staging-teardown environment only, which needs no approval,
# so the 22:00 schedule runs unattended. Its rights are the apply role's, and it is not the role the budget's action
# stops: past the budget nothing new can be applied, and what exists can still be taken down (ADR 0066).
data "aws_iam_policy_document" "teardown_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${local.repository}:environment:staging-teardown"]
    }
  }
}

resource "aws_iam_role" "teardown" {
  name                 = "freightflow-ci-teardown"
  description          = "Takes staging down from main of ${local.repository}, manually or at 22:00 Windhoek time"
  assume_role_policy   = data.aws_iam_policy_document.teardown_trust.json
  max_session_duration = 10800
}

resource "aws_iam_role_policy_attachment" "teardown_power_user" {
  role       = aws_iam_role.teardown.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/PowerUserAccess"
}

resource "aws_iam_role_policy" "teardown_iam" {
  name   = "own-iam"
  role   = aws_iam_role.teardown.id
  policy = data.aws_iam_policy_document.apply_iam.json
}

# After a deploy, the smoke test and the invariant audit run against staging through its public edge (section 3): the
# job needs the realm's demo logins and nothing else. Its own role, assumable only from the staging-verify environment
# (no approval: it changes nothing), may read that one secret, decrypting it only through Secrets Manager.
data "aws_iam_policy_document" "verify_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${local.repository}:environment:staging-verify"]
    }
  }
}

resource "aws_iam_role" "verify" {
  name                 = "freightflow-ci-verify"
  description          = "Smoke test and invariant audit of staging after a deploy, from ${local.repository}"
  assume_role_policy   = data.aws_iam_policy_document.verify_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "verify" {
  statement {
    sid       = "TheRealmsDemoLogins"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = ["arn:${data.aws_partition.current.partition}:secretsmanager:${var.region}:${local.account_id}:secret:freightflow/staging/keycloak/realm-*"]
  }
  statement {
    sid       = "DecryptThroughSecretsManager"
    actions   = ["kms:Decrypt"]
    resources = ["arn:${data.aws_partition.current.partition}:kms:${var.region}:${local.account_id}:key/*"]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["secretsmanager.${var.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "verify" {
  name   = "realm-logins"
  role   = aws_iam_role.verify.id
  policy = data.aws_iam_policy_document.verify.json
}
