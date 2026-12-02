output "primary_vault_arn" {
  value = aws_backup_vault.primary.arn
}

output "copy_vault_arn" {
  value = aws_backup_vault.copy.arn
}

output "plan_id" {
  value = aws_backup_plan.rds.id
}
