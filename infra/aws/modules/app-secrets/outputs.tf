output "prefix" {
  description = "Where the environment's secrets are: the ExternalSecrets' remote keys (deploy/environments/<env>)."
  value       = local.prefix
}

output "filled_by_hand" {
  description = "Secrets the operator puts a value in after the first apply (docs/deployment.md)."
  value = [aws_secretsmanager_secret.smtp.name, aws_secretsmanager_secret.dcsa_carrier.name,
  aws_secretsmanager_secret.alerting.name]
}

output "external_secrets_role_arn" {
  value = aws_iam_role.external_secrets.arn
}
