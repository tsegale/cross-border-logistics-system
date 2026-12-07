output "primary_endpoint" {
  description = "The writer's DNS name: it stays the same through a failover."
  value       = aws_elasticache_replication_group.this.primary_endpoint_address
}

output "gateway_secret_arn" {
  description = "The gateway user's password, for External Secrets."
  value       = aws_secretsmanager_secret.gateway.arn
}

output "security_group_id" {
  value = aws_security_group.valkey.id
}

output "replication_group_id" {
  value = aws_elasticache_replication_group.this.replication_group_id
}
