output "cluster_name" {
  value = module.eks.cluster_name
}

output "cluster_endpoint" {
  value = module.eks.cluster_endpoint
}

output "karpenter" {
  description = "For Karpenter's chart and EC2NodeClass (deploy/platform)."
  value = {
    node_role          = module.eks.node_role_name
    interruption_queue = module.eks.karpenter_queue_name
  }
}

output "postgres_endpoints" {
  value = module.rds.endpoints
}

output "postgres_master_secrets" {
  description = "RDS-managed master secrets: read only by the database bootstrap Job."
  value       = module.rds.master_secret_arns
}

output "valkey_endpoint" {
  value = module.valkey.primary_endpoint
}

output "valkey_gateway_secret" {
  value = module.valkey.gateway_secret_arn
}

output "name_servers" {
  description = "Add these as NS records for the zone at name.com."
  value       = module.edge.name_servers
}

output "certificate_arn" {
  value = module.edge.certificate_arn
}

output "web_acl_arn" {
  value = module.edge.web_acl_arn
}

output "secrets_to_fill" {
  description = "Secrets Manager secrets the operator puts a value in after the first apply (docs/deployment.md)."
  value       = module.app_secrets.filled_by_hand
}

output "kms_key_arn" {
  description = "The environment's key: Kafka's storage class encrypts its volumes with it."
  value       = module.kms.key_arn
}

output "secrets_prefix" {
  description = "Where External Secrets reads the application's secrets (ADR 0060)."
  value       = module.app_secrets.prefix
}

output "region" {
  value = var.region
}
