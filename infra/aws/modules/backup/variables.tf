variable "name" {
  description = "Prefix of the plan and role, e.g. freightflow-staging."
  type        = string
}

variable "primary_vault_name" {
  description = "The locked vault in this region (infra/aws/standing)."
  type        = string
}

variable "copy_vault_arn" {
  description = "The locked vault in the backup region (infra/aws/standing)."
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

variable "backup_account_vault_arn" {
  description = "A locked vault in a separate backup account; the only copy that survives this account's closure."
  type        = string
  default     = null
}
