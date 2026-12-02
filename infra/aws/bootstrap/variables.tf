variable "region" {
  description = "Where the state lives: the region of the environments (eu-central-1, Frankfurt)."
  type        = string
  default     = "eu-central-1"
}

variable "owner" {
  description = "The owner tag on every resource: who answers for it."
  type        = string
}

variable "github_owner" {
  description = "The GitHub account that owns the repository whose workflows may assume the CI roles."
  type        = string
}

variable "github_repository" {
  description = "The repository whose workflows may assume the CI roles."
  type        = string
  default     = "cross-border-logistics-system"
}

variable "apply_environments" {
  description = "GitHub environments (each needing the owner's approval) whose jobs may assume the apply role."
  type        = list(string)
  default     = ["staging"]
}
