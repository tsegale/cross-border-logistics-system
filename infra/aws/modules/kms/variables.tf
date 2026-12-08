variable "name" {
  description = "The environment, e.g. staging: the key's alias is alias/freightflow-<name>."
  type        = string
}

variable "region" {
  description = "The key's region; CloudWatch Logs there may use it for this environment's log groups."
  type        = string
}

variable "shared_with_account_ids" {
  description = "Other accounts that may use the key: the backup account (ADR 0056), whose vault receives copies."
  type        = list(string)
  default     = []
}
