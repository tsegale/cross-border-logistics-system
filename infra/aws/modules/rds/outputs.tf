output "endpoints" {
  description = "host:port per database, for the services' JDBC URLs (sslmode=verify-full)."
  value       = { for key, db in aws_db_instance.this : key => db.endpoint }
}

output "addresses" {
  value = { for key, db in aws_db_instance.this : key => db.address }
}

output "arns" {
  value = { for key, db in aws_db_instance.this : key => db.arn }
}

output "master_secret_arns" {
  description = "Secrets Manager secrets RDS manages for each master user; read only by the database bootstrap Job."
  value       = { for key, db in aws_db_instance.this : key => db.master_user_secret[0].secret_arn }
}

output "security_group_id" {
  value = aws_security_group.postgres.id
}
