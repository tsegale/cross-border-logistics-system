variable "name" {
  description = "Prefix of every identifier, e.g. freightflow-staging."
  type        = string
}

variable "region" {
  type = string
}

variable "kms_key_arn" {
  description = "The environment's key, which encrypts the alerts topic."
  type        = string
}

variable "emails" {
  description = "Where alarms are mailed: the owner's on-call address (a secret in CI, never in git)."
  type        = list(string)
  sensitive   = true
}

variable "databases" {
  description = "The RDS databases' keys (module rds): each instance is <name>-<key>."
  type        = set(string)
}

variable "connection_alarm" {
  description = "Connections per database past which to alarm: under the environment's budget limit (ADR 0063)."
  type        = number
  default     = 180
}

variable "valkey_replication_group_id" {
  type = string
}

variable "valkey_nodes" {
  description = "The replication group's cache clusters: <group>-001 and so on."
  type        = number
  default     = 2
}

variable "load_balancer_arn_suffix" {
  type = string
}

variable "target_group_arn_suffix" {
  type = string
}

variable "web_acl_name" {
  type = string
}

variable "waf_blocked_alarm" {
  type    = number
  default = 1000
}

variable "nat_gateway_id" {
  type = string
}
