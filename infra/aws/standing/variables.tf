variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "backup_region" {
  type    = string
  default = "eu-west-1"
}

variable "backup_account_vault_arn" {
  description = "A locked vault in a separate backup account (ADR 0056); null or empty until that account exists."
  type        = string
  default     = null
}

variable "owner" {
  description = "The owner tag on every resource: who answers for it."
  type        = string
}

variable "environment" {
  description = "The environment these outlive; its secrets and topic keep its names."
  type        = string
  default     = "staging"
}

variable "zone_name" {
  description = "The delegated subdomain; api. lives under it (ADR 0057)."
  type        = string
  default     = "staging.freightflow.mrparata.codes"
}

variable "monthly_budget_usd" {
  description = "The account's monthly budget; at 100 % actually spent, CI's applies stop (ADR 0066)."
  type        = number
}

variable "emails" {
  description = "Who receives the budget's mails and the alarms: set in the untracked terraform.tfvars, never in git."
  type        = list(string)
  sensitive   = true
}

variable "apply_role_name" {
  description = "The role the budget's action stops (infra/aws/bootstrap)."
  type        = string
  default     = "freightflow-ci-apply"
}
