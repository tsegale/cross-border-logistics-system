variable "name" {
  description = "Prefix of every identifier, e.g. freightflow-staging."
  type        = string
}

variable "databases" {
  description = "One instance per database (ADR 0051): key = the service, db_name = the database inside it."
  type = map(object({
    db_name        = string
    instance_class = string
    storage_gb     = number
    max_storage_gb = number
  }))
}

variable "engine_version" {
  description = "PostgreSQL major version: RDS picks its default minor and upgrades minors in the maintenance window."
  type        = string
  default     = "17"
}

variable "multi_az" {
  description = "A standby in another zone. false only for the scaled-down environment (docs/benchmarks/cloud-cost.md)."
  type        = bool
  default     = true
}

variable "vpc_id" {
  type = string
}

variable "private_subnet_ids" {
  type = list(string)
}

variable "client_security_group_id" {
  description = "The security group allowed to connect: the EKS cluster's."
  type        = string
}

variable "kms_key_arn" {
  description = "The environment's key: storage, the master secret, Performance Insights."
  type        = string
}

variable "backup_retention_days" {
  description = "Point-in-time recovery window, here and in the backup region (1 to 35)."
  type        = number
  validation {
    condition     = var.backup_retention_days >= 1 && var.backup_retention_days <= 35
    error_message = "RDS keeps automated backups for 1 to 35 days."
  }
}

variable "replicate_backups" {
  description = "Replicate automated backups to the backup region."
  type        = bool
  default     = true
}

variable "backup_region_kms_key_arn" {
  description = "A key in the backup region for the replicated backups."
  type        = string
}

variable "performance_insights" {
  description = "Performance Insights, 7 days (the free retention)."
  type        = bool
  default     = true
}

variable "deletion_protection" {
  description = "true in production; staging is torn down and rebuilt (section 1, cost controls)."
  type        = bool
}

variable "keep_backups_on_delete" {
  description = "On delete, take a final snapshot and keep the automated backups (production); off for staging's sessions."
  type        = bool
  default     = true
}
