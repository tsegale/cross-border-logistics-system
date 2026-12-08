# The locked vaults (ADR 0056): continuous backups and daily snapshots in this region, their copies in the backup
# region, both under Vault Lock in compliance mode. In infra/aws/standing, not in an environment (ADR 0066): a locked
# vault cannot be deleted while it holds recovery points, nor its lock once the grace time is over, so it outlives
# every session; staging's backup plan (module backup) writes into it.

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
