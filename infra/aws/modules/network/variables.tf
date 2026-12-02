variable "name" {
  description = "Name of the VPC and prefix of its parts, e.g. freightflow-staging."
  type        = string
}

variable "region" {
  description = "The region, for the S3 endpoint's service name."
  type        = string
}

variable "cidr" {
  description = "The VPC's /16 (ADR 0052: 10.40.0.0/16 staging, 10.50.0.0/16 production)."
  type        = string
  validation {
    condition     = can(cidrhost(var.cidr, 0)) && endswith(var.cidr, "/16")
    error_message = "The VPC is a /16: three /20 private and three /24 public subnets are carved from it."
  }
}

variable "cluster_name" {
  description = "The EKS cluster whose Karpenter discovers the private subnets by tag."
  type        = string
}

variable "kms_key_arn" {
  description = "The environment's KMS key, for the flow log group."
  type        = string
}

variable "environment" {
  description = "The environment (staging, production): log groups live under /freightflow/<environment>/."
  type        = string
}
