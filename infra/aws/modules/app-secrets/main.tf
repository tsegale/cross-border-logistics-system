# The application's secrets in Secrets Manager, synced into the cluster by External Secrets (ADR 0060), under the same
# names and keys as secrets/ gives compose and kind. Two kinds:
#
#   generated here   passwords no person types: the database roles', the realm's clients and demo users. OpenTofu's
#                    state holds them too, which is why it is encrypted (ADR 0050), as the Valkey user's (ADR 0055).
#   filled by hand   credentials an outside party issues: Amazon SES's SMTP login and the carrier's DCSA secret. Only the
#                    secret is made here; its value is put by the operator (docs/deployment.md), never in this state.

locals {
  prefix = "freightflow/${var.environment}"
}

resource "random_password" "owner" {
  for_each = setunion(var.databases, ["keycloak"])
  length   = 40
  special  = false
}

resource "random_password" "app" {
  for_each = var.databases
  length   = 40
  special  = false
}

resource "random_password" "monitoring" {
  length  = 40
  special = false
}

resource "random_password" "realm" {
  for_each = var.realm_secret_keys
  length   = 32
  special  = false
}

# One secret per database: the owner's login (the migrate Job and the bootstrap Job) and the runtime role's password
# (the service, and the owner's afterMigrate.sql, which sets it).
resource "aws_secretsmanager_secret" "database" {
  for_each   = setunion(var.databases, ["keycloak"])
  name       = "${local.prefix}/db/${each.key}"
  kms_key_id = var.kms_key_arn
}

resource "aws_secretsmanager_secret_version" "database" {
  for_each  = aws_secretsmanager_secret.database
  secret_id = each.value.id
  secret_string = jsonencode(merge(
    { owner_username = each.key, owner_password = random_password.owner[each.key].result },
    contains(var.databases, each.key) ? { app_password = random_password.app[each.key].result } : {},
  ))
}

resource "aws_secretsmanager_secret" "monitoring" {
  name       = "${local.prefix}/db/monitoring"
  kms_key_id = var.kms_key_arn
}

resource "aws_secretsmanager_secret_version" "monitoring" {
  secret_id     = aws_secretsmanager_secret.monitoring.id
  secret_string = jsonencode({ password = random_password.monitoring.result })
}

resource "aws_secretsmanager_secret" "realm" {
  name       = "${local.prefix}/keycloak/realm"
  kms_key_id = var.kms_key_arn
}

resource "aws_secretsmanager_secret_version" "realm" {
  secret_id     = aws_secretsmanager_secret.realm.id
  secret_string = jsonencode({ for key, password in random_password.realm : key => password.result })
}

# Filled by hand: {"username": "...", "password": "..."}, SES's SMTP credentials for the environment's identity.
resource "aws_secretsmanager_secret" "smtp" {
  name       = "${local.prefix}/smtp"
  kms_key_id = var.kms_key_arn
}

# Filled by hand: {"secret": "..."}, the Notification-Signature key agreed with the carrier (ADR 0037).
resource "aws_secretsmanager_secret" "dcsa_carrier" {
  name       = "${local.prefix}/dcsa/carrier-kalahari-freight"
  kms_key_id = var.kms_key_arn
}

# --- External Secrets' identity: read these secrets and nothing else (EKS Pod Identity) -----------------------------

data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "external_secrets" {
  name               = "${var.name}-external-secrets"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

data "aws_iam_policy_document" "external_secrets" {
  statement {
    sid     = "ReadTheEnvironmentsSecrets"
    actions = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = concat(
      [for secret in concat(values(aws_secretsmanager_secret.database), [
        aws_secretsmanager_secret.monitoring, aws_secretsmanager_secret.realm, aws_secretsmanager_secret.smtp,
        aws_secretsmanager_secret.dcsa_carrier,
      ]) : secret.arn],
      var.readable_secret_arns,
    )
  }
  statement {
    sid       = "DecryptThemWithTheEnvironmentsKey"
    actions   = ["kms:Decrypt"]
    resources = [var.kms_key_arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["secretsmanager.${data.aws_region.current.region}.amazonaws.com"]
    }
  }
}

data "aws_region" "current" {}

resource "aws_iam_role_policy" "external_secrets" {
  name   = "read-environment-secrets"
  role   = aws_iam_role.external_secrets.id
  policy = data.aws_iam_policy_document.external_secrets.json
}

resource "aws_eks_pod_identity_association" "external_secrets" {
  cluster_name    = var.cluster_name
  namespace       = "external-secrets"
  service_account = "external-secrets"
  role_arn        = aws_iam_role.external_secrets.arn
}
