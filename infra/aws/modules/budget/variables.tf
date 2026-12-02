variable "name" {
  type = string
}

variable "environment" {
  description = "The environment tag value the budget filters on."
  type        = string
}

variable "monthly_limit_usd" {
  type = number
}

variable "emails" {
  description = "Who is told: set in the untracked terraform.tfvars, never in git."
  type        = list(string)
}
