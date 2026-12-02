# Backups an attacker who owns the account cannot erase (ADR 0056): AWS Backup takes continuous backups of every RDS
# instance (point-in-time, in this region) and a daily snapshot copied to a vault in the backup region, both vaults
# under Vault Lock in compliance mode. Optionally a further copy to a vault in a separate backup account, which is
# the only copy that survives the account itself being closed.

terraform {
  required_version = "~> 1.13"
  required_providers {
    aws = {
      source                = "hashicorp/aws"
      version               = "~> 6.74"
      configuration_aliases = [aws.backup_region]
    }
  }
}

data "aws_partition" "current" {}

resource "aws_backup_vault" "primary" {
  name        = "${var.name}-primary"
  kms_key_arn = var.kms_key_arn
}

resource "aws_backup_vault_lock_configuration" "primary" {
  backup_vault_name   = aws_backup_vault.primary.name
  min_retention_days  = var.min_retention_days
  max_retention_days  = var.max_retention_days
  changeable_for_days = var.lock_grace_days
}

resource "aws_backup_vault" "copy" {
  provider    = aws.backup_region
  name        = "${var.name}-copy"
  kms_key_arn = var.backup_region_kms_key_arn
}

resource "aws_backup_vault_lock_configuration" "copy" {
  provider            = aws.backup_region
  backup_vault_name   = aws_backup_vault.copy.name
  min_retention_days  = var.min_retention_days
  max_retention_days  = var.max_retention_days
  changeable_for_days = var.lock_grace_days
}

resource "aws_backup_plan" "rds" {
  name = "${var.name}-rds"

  # Point-in-time recovery to the second, for as long as RDS allows continuous backups (up to 35 days).
  rule {
    rule_name                = "continuous"
    target_vault_name        = aws_backup_vault.primary.name
    schedule                 = "cron(0 1 * * ? *)"
    enable_continuous_backup = true
    start_window             = 60
    completion_window        = 180
    lifecycle {
      delete_after = var.continuous_retention_days
    }
  }

  # Continuous backups cannot be copied across regions (AWS Backup copies no transaction logs): a daily snapshot is,
  # to the locked vault in the backup region and, when one is given, to the backup account's.
  rule {
    rule_name         = "daily-snapshot"
    target_vault_name = aws_backup_vault.primary.name
    schedule          = "cron(0 3 * * ? *)"
    start_window      = 60
    completion_window = 180
    lifecycle {
      delete_after = var.snapshot_retention_days
    }
    copy_action {
      destination_vault_arn = aws_backup_vault.copy.arn
      lifecycle {
        delete_after = var.snapshot_retention_days
      }
    }
    dynamic "copy_action" {
      for_each = var.backup_account_vault_arn == null ? [] : [var.backup_account_vault_arn]
      content {
        destination_vault_arn = copy_action.value
        lifecycle {
          delete_after = var.snapshot_retention_days
        }
      }
    }
  }
}

data "aws_iam_policy_document" "backup_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["backup.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "backup" {
  name               = "${var.name}-backup"
  assume_role_policy = data.aws_iam_policy_document.backup_trust.json
}

resource "aws_iam_role_policy_attachment" "backup" {
  for_each   = toset(["AWSBackupServiceRolePolicyForBackup", "AWSBackupServiceRolePolicyForRestores"])
  role       = aws_iam_role.backup.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/${each.value}"
}

resource "aws_backup_selection" "rds" {
  name         = "${var.name}-rds"
  plan_id      = aws_backup_plan.rds.id
  iam_role_arn = aws_iam_role.backup.arn
  resources    = var.rds_instance_arns
}
