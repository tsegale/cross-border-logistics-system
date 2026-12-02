variable "name" {
  description = "Prefix, e.g. freightflow-staging."
  type        = string
}

variable "environment" {
  type = string
}

variable "zone_name" {
  description = "The delegated subdomain, e.g. staging.freightflow.mrparata.codes; api. and auth. live under it."
  type        = string
}

variable "carrier_source_cidrs" {
  description = "The carriers' published source addresses; empty leaves the webhook path open to rate limits only."
  type        = list(string)
  default     = []
}

variable "webhook_rate_limit" {
  description = "Webhook requests per source address per 5 minutes before WAF blocks it."
  type        = number
  default     = 300
}

variable "address_rate_limit" {
  description = "Requests per source address per 5 minutes, all paths, before WAF blocks it."
  type        = number
  default     = 6000
}
