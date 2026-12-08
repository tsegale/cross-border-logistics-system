output "primary_vault_name" {
  value = aws_backup_vault.primary.name
}

output "primary_vault_arn" {
  value = aws_backup_vault.primary.arn
}

output "copy_vault_arn" {
  value = aws_backup_vault.copy.arn
}
