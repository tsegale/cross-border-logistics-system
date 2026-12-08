output "prefix" {
  description = "Where the environment's secrets are: the ExternalSecrets' remote keys (deploy/environments/<env>)."
  value       = local.prefix
}

output "external_secrets_role_arn" {
  value = aws_iam_role.external_secrets.arn
}
