variable "name" {
  description = "The environment, e.g. staging: the key's alias is alias/freightflow-<name>."
  type        = string
}

variable "region" {
  description = "The key's region; CloudWatch Logs there may use it for this environment's log groups."
  type        = string
}
