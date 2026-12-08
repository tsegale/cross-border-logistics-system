output "state_bucket" {
  description = "The S3 bucket every environment's backend points at."
  value       = aws_s3_bucket.state.bucket
}

output "state_key_arn" {
  description = "The KMS key of the state bucket and of OpenTofu's state encryption."
  value       = aws_kms_key.state.arn
}

output "plan_role_arn" {
  description = "Assumed by pull requests' plan jobs (GitHub variable AWS_PLAN_ROLE_ARN)."
  value       = aws_iam_role.plan.arn
}

output "apply_role_arn" {
  description = "Assumed by main's apply jobs in an approved environment (GitHub variable AWS_APPLY_ROLE_ARN)."
  value       = aws_iam_role.apply.arn
}

output "verify_role_arn" {
  description = "Assumed by the post-deploy check in the staging-verify environment (GitHub variable AWS_VERIFY_ROLE_ARN)."
  value       = aws_iam_role.verify.arn
}

output "teardown_role_arn" {
  description = "Assumed by the staging teardown in the staging-teardown environment (GitHub variable AWS_TEARDOWN_ROLE_ARN)."
  value       = aws_iam_role.teardown.arn
}
