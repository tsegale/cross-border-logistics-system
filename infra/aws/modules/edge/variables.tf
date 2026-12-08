variable "name" {
  description = "Prefix, e.g. freightflow-staging."
  type        = string
}

variable "environment" {
  type = string
}

variable "zone_id" {
  description = "The delegated zone (infra/aws/standing), where the api. alias is written."
  type        = string
}

variable "certificate_arn" {
  description = "The zone's certificate (infra/aws/standing), on the HTTPS listener."
  type        = string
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

variable "vpc_id" {
  type = string
}

variable "public_subnet_ids" {
  description = "The load balancer's subnets, one per zone (module network)."
  type        = list(string)
}

variable "targets_security_group_id" {
  description = "The security group the gateway's pods carry: the EKS cluster security group (module eks)."
  type        = string
}

variable "deletion_protection" {
  description = "Refuse to delete the load balancer (production); off for staging, which is taken down and rebuilt."
  type        = bool
  default     = false
}
