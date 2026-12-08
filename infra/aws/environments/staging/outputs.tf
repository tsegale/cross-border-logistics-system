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

output "target_group_arn" {
  description = "The gateway's TargetGroupBinding binds its pods here (aws.yaml)."
  value       = module.edge.target_group_arn
}

output "certificate_arn" {
  value = data.aws_acm_certificate.standing.arn
}

output "web_acl_arn" {
  value = module.edge.web_acl_arn
}

output "kms_key_arn" {
  description = "The environment's key: Kafka's storage class encrypts its volumes with it."
  value       = local.kms_key_arn
}

output "secrets_prefix" {
  description = "Where External Secrets reads the application's secrets (ADR 0060)."
  value       = module.app_secrets.prefix
}

output "region" {
  value = var.region
}

output "cluster_security_group_id" {
  description = "The security group Karpenter's nodes join (EC2NodeClass): RDS and ElastiCache admit it."
  value       = module.eks.cluster_security_group_id
}

output "vpc_id" {
  description = "For the AWS Load Balancer Controller, which cannot read it from the nodes' metadata (hop limit 1)."
  value       = module.network.vpc_id
}
