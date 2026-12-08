# The environment's customer-managed key: RDS, EBS, ElastiCache, Secrets Manager, CloudWatch Logs and the backups in
# this region encrypt with it (ADR 0051). Made by infra/aws/standing (ADR 0066), because the locked recovery points it
# encrypts outlive every session and must stay readable. Rotated yearly by KMS. The account administers it through IAM; CloudWatch
# Logs gets the grant it needs explicitly, because it does not act through IAM principals of the account. A separate
# backup account (ADR 0056) may use it to copy the recovery points it encrypts into its own vault, as AWS Backup's
# cross-account copy requires for a customer managed key.

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

data "aws_iam_policy_document" "key" {
  statement {
    sid       = "AccountAdministersThroughIam"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }
  statement {
    sid       = "CloudWatchLogsOfThisEnvironment"
    actions   = ["kms:Encrypt*", "kms:Decrypt*", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["logs.${var.region}.amazonaws.com"]
    }
    condition {
      test     = "ArnLike"
      variable = "kms:EncryptionContext:aws:logs:arn"
      values   = ["arn:${data.aws_partition.current.partition}:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/freightflow/${var.name}/*", "arn:${data.aws_partition.current.partition}:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/eks/freightflow-${var.name}/*", "arn:${data.aws_partition.current.partition}:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/rds/instance/freightflow-${var.name}-*"]
    }
  }
  # CloudWatch alarms and EventBridge publish to the alerts topic, which this key encrypts (infra/aws/standing).
  statement {
    sid       = "AlarmsPublishToTheEncryptedTopic"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey*"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com", "events.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  dynamic "statement" {
    for_each = length(var.shared_with_account_ids) == 0 ? [] : [1]
    content {
      sid       = "BackupAccountCopiesRecoveryPoints"
      actions   = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:DescribeKey"]
      resources = ["*"]
      principals {
        type        = "AWS"
        identifiers = [for id in var.shared_with_account_ids : "arn:${data.aws_partition.current.partition}:iam::${id}:root"]
      }
    }
  }
  dynamic "statement" {
    for_each = length(var.shared_with_account_ids) == 0 ? [] : [1]
    content {
      sid       = "BackupAccountGrantsForAwsServices"
      actions   = ["kms:CreateGrant", "kms:ListGrants", "kms:RevokeGrant"]
      resources = ["*"]
      principals {
        type        = "AWS"
        identifiers = [for id in var.shared_with_account_ids : "arn:${data.aws_partition.current.partition}:iam::${id}:root"]
      }
      condition {
        test     = "Bool"
        variable = "kms:GrantIsForAWSResource"
        values   = ["true"]
      }
    }
  }
}

resource "aws_kms_key" "this" {
  description             = "FreightFlow ${var.name}: data at rest (ADR 0051)"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.key.json
}

resource "aws_kms_alias" "this" {
  name          = "alias/freightflow-${var.name}"
  target_key_id = aws_kms_key.this.key_id
}
