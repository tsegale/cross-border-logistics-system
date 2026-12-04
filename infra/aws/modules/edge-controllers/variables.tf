variable "name" {
  description = "Prefix of every identifier, e.g. freightflow-staging."
  type        = string
}

variable "cluster_name" {
  type = string
}

variable "zone_id" {
  description = "The delegated Route 53 zone external-dns may change (module edge)."
  type        = string
}

variable "zone_name" {
  description = "Its name, e.g. staging.freightflow.mrparata.codes: records outside it are refused."
  type        = string
}
