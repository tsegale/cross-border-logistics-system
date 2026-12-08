variable "name" {
  description = "Prefix of every identifier, e.g. freightflow-staging."
  type        = string
}

variable "environment" {
  description = "staging or production: the Secrets Manager path freightflow/<environment>/..."
  type        = string
}

variable "engine_version" {
  description = "Valkey major.minor on ElastiCache (ADR 0055)."
  type        = string
  default     = "9.1"
}

variable "node_type" {
  type    = string
  default = "cache.t4g.small"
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
  type = string
}

variable "password_version" {
  description = "Raise it to rotate the gateway's password, in Secrets Manager and on the user together (ADR 0064)."
  type        = number
  default     = 1
}

variable "recovery_window_days" {
  description = "Days the deleted AUTH secret can be restored; 0 deletes it at once."
  type        = number
  default     = 30
}
