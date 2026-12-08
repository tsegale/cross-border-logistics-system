output "name_servers" {
  description = "The NS records to add at the parent domain's registrar (name.com), once."
  value       = aws_route53_zone.this.name_servers
}

output "zone_id" {
  value = aws_route53_zone.this.zone_id
}

output "certificate_arn" {
  value = aws_acm_certificate_validation.this.certificate_arn
}

output "certificate_not_after" {
  description = "When the certificate expires; ACM does not renew it while no session uses it."
  value       = aws_acm_certificate.this.not_after
}

output "alerts_topic_arn" {
  value = aws_sns_topic.alerts.arn
}

output "key_arn" {
  description = "Staging's key (alias/freightflow-staging): its data, the secrets filled by hand, the alerts topic."
  value       = module.kms.key_arn
}

output "primary_vault_arn" {
  value = module.backup_vaults.primary_vault_arn
}

output "copy_vault_arn" {
  value = module.backup_vaults.copy_vault_arn
}

output "secrets_to_fill" {
  description = "Secrets Manager secrets the owner puts a value in once (docs/deployment.md)."
  value       = [aws_secretsmanager_secret.smtp.name, aws_secretsmanager_secret.alerting.name, aws_secretsmanager_secret.dcsa_carrier.name]
}
