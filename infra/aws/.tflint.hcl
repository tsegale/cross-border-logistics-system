# tflint for every OpenTofu root and module under infra/aws (CI job "OpenTofu fmt, validate, tflint"): the
# Terraform language rules, and the AWS ruleset, which knows each resource's valid values (instance types, engine
# versions, ARN shapes) and so catches a typo before a plan does.
config {
  call_module_type = "local"
}

plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "aws" {
  enabled = true
  version = "0.50.0"
  source  = "github.com/terraform-linters/tflint-ruleset-aws"
}
