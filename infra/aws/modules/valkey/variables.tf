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
