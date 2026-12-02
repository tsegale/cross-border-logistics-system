variable "name" {
  description = "Prefix of the vaults, plan and role, e.g. freightflow-staging."
  type        = string
}

variable "kms_key_arn" {
  description = "The environment's key, for the primary vault."
  type        = string
}

variable "backup_region_kms_key_arn" {
  description = "A key in the backup region, for the copy vault."
  type        = string
}

variable "rds_instance_arns" {
  description = "The RDS instances to back up (ADR 0051)."
  type        = list(string)
}

variable "continuous_retention_days" {
  description = "Point-in-time window of the continuous backups (at most 35)."
  type        = number
  validation {
    condition     = var.continuous_retention_days >= 1 && var.continuous_retention_days <= 35
    error_message = "AWS Backup keeps continuous RDS backups for at most 35 days."
  }
}

variable "snapshot_retention_days" {
  description = "How long the daily snapshots and their copies are kept."
  type        = number
}

variable "min_retention_days" {
  description = "Vault Lock: no recovery point may be deleted younger than this, by anyone."
  type        = number
}

variable "max_retention_days" {
  description = "Vault Lock: no recovery point may be kept longer than this."
  type        = number
}

variable "lock_grace_days" {
  description = "Vault Lock's grace time (at least 3): after it, the lock is immutable, for AWS and the root user too."
  type        = number
  default     = 3
  validation {
    condition     = var.lock_grace_days >= 3
    error_message = "AWS Backup requires a grace time of at least 3 days for a compliance-mode lock."
  }
}

variable "backup_account_vault_arn" {
  description = "A locked vault in a separate backup account; the only copy that survives this account's closure."
  type        = string
  default     = null
}
