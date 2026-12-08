variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "backup_region" {
  description = "Where replicated backups and the locked vault's copies live (eu-west-1, Ireland: in the EU)."
  type        = string
  default     = "eu-west-1"
}

variable "owner" {
  description = "The owner tag: who answers for staging."
  type        = string
}

variable "vpc_cidr" {
  type    = string
  default = "10.40.0.0/16"
}

variable "kubernetes_version" {
  type    = string
  default = "1.37"
}

variable "system_instance_type" {
  type    = string
  default = "m7g.large"
}

variable "cluster_admin_arns" {
  description = "IAM roles with cluster-admin: the CI apply role and the operators' SSO role."
  type        = list(string)
}

variable "databases" {
  description = "One RDS instance per database (ADR 0051)."
  type = map(object({
    db_name        = string
    instance_class = string
    storage_gb     = number
    max_storage_gb = number
  }))
  default = {
    banking      = { db_name = "banking", instance_class = "db.t4g.small", storage_gb = 20, max_storage_gb = 100 }
    logistics    = { db_name = "logistics", instance_class = "db.t4g.small", storage_gb = 20, max_storage_gb = 100 }
    notification = { db_name = "notification", instance_class = "db.t4g.small", storage_gb = 20, max_storage_gb = 100 }
    keycloak     = { db_name = "keycloak", instance_class = "db.t4g.small", storage_gb = 20, max_storage_gb = 100 }
  }
}

variable "rds_multi_az" {
  type    = bool
  default = true
}

variable "valkey_node_type" {
  type    = string
  default = "cache.t4g.small"
}

variable "dns_zone" {
  description = "The subdomain delegated to Route 53 (ADR 0057)."
  type        = string
  default     = "staging.freightflow.mrparata.codes"
}

variable "carrier_source_cidrs" {
  description = "The carriers' published source addresses for the WAF allowlist; empty in staging (the simulator)."
  type        = list(string)
  default     = []
}

variable "monthly_budget_usd" {
  type = number
}

variable "budget_emails" {
  description = "Set in the untracked terraform.tfvars (or TF_VAR_budget_emails in CI), never in git."
  type        = list(string)
}

variable "backup_account_vault_arn" {
  description = "A locked vault in a separate backup account (ADR 0056); null or empty until that account exists."
  type        = string
  default     = null
  validation {
    condition     = var.backup_account_vault_arn == null || var.backup_account_vault_arn == "" || can(regex("^arn:aws:backup:[a-z0-9-]+:[0-9]{12}:backup-vault:.+$", var.backup_account_vault_arn))
    error_message = "A backup vault's ARN, arn:aws:backup:<region>:<account>:backup-vault:<name>."
  }
}
