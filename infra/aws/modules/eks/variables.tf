variable "name" {
  description = "The cluster's name, e.g. freightflow-staging; IAM roles and policies take it as their prefix."
  type        = string
  validation {
    condition     = startswith(var.name, "freightflow-")
    error_message = "The CI apply role may only manage IAM named freightflow-* (infra/aws/bootstrap)."
  }
}

variable "region" {
  type = string
}

variable "kubernetes_version" {
  description = "EKS minor version, in standard support (ADR 0053)."
  type        = string
  default     = "1.37"
}

variable "vpc_id" {
  type = string
}

variable "private_subnet_ids" {
  description = "One private subnet per zone: the control plane's interfaces and the system nodes."
  type        = list(string)
}

variable "public_access_cidrs" {
  description = "Who may reach the public API endpoint; access is still by IAM alone (ADR 0053)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "kms_key_arn" {
  description = "The environment's key: Kubernetes secrets, node volumes, the control plane's logs."
  type        = string
}

variable "admin_principal_arns" {
  description = "IAM roles given cluster-admin through access entries: the CI apply role and the people who operate."
  type        = list(string)
}

variable "system_instance_type" {
  description = "The managed group's instance type (Graviton, ADR 0053)."
  type        = string
  default     = "m7g.large"
}

variable "system_node_count" {
  description = "Fixed size of the managed group: one node per zone."
  type        = number
  default     = 3
}

variable "tags" {
  description = "Tags for the instances and volumes the launch template creates (default_tags do not reach them)."
  type        = map(string)
}
