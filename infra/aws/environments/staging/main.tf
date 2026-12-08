# FreightFlow staging in eu-central-1 across three zones (Phase 8). Production is laid out beside it, not applied.

locals {
  environment = "staging"
  kms_key_arn = data.aws_kms_alias.environment.target_key_arn
  name        = "freightflow-${local.environment}"
  tags = {
    environment = local.environment
    service     = "freightflow"
    owner       = var.owner
    managed-by  = "opentofu"
  }
  # GitHub passes an unset variable as an empty string: no backup account either way.
  backup_account_vault_arn = var.backup_account_vault_arn == "" ? null : var.backup_account_vault_arn
}

# What outlives every session (infra/aws/standing, ADR 0066): the zone, its certificate, the alerts topic, the secrets
# filled by hand, the environment's keys and the locked backup vaults. Read here, never changed.
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

data "aws_route53_zone" "standing" {
  name = var.dns_zone
}

data "aws_acm_certificate" "standing" {
  domain      = var.dns_zone
  statuses    = ["ISSUED"]
  key_types   = ["EC_prime256v1"]
  most_recent = true
}

data "aws_sns_topic" "alerts" {
  name = "${local.name}-alerts"
}

# The environment's keys are standing's too: the locked recovery points they encrypt outlive every session.
data "aws_kms_alias" "environment" {
  name = "alias/freightflow-${local.environment}"
}

data "aws_kms_alias" "backup_region" {
  provider = aws.backup_region
  name     = "alias/freightflow-${local.environment}-backup"
}

data "aws_secretsmanager_secret" "filled_by_hand" {
  for_each = toset(["smtp", "alerting", "dcsa/carrier-kalahari-freight"])
  name     = "freightflow/${local.environment}/${each.key}"
}

module "network" {
  source       = "../../modules/network"
  name         = local.name
  environment  = local.environment
  region       = var.region
  cidr         = var.vpc_cidr
  cluster_name = local.name
  kms_key_arn  = local.kms_key_arn
}

module "eks" {
  source               = "../../modules/eks"
  name                 = local.name
  region               = var.region
  kubernetes_version   = var.kubernetes_version
  vpc_id               = module.network.vpc_id
  private_subnet_ids   = module.network.private_subnet_ids
  kms_key_arn          = local.kms_key_arn
  admin_principal_arns = var.cluster_admin_arns
  system_instance_type = var.system_instance_type
  system_node_count    = 3
  tags                 = local.tags
}

module "rds" {
  source    = "../../modules/rds"
  providers = { aws = aws, aws.backup_region = aws.backup_region }

  name                      = local.name
  databases                 = var.databases
  multi_az                  = var.rds_multi_az
  vpc_id                    = module.network.vpc_id
  private_subnet_ids        = module.network.private_subnet_ids
  client_security_group_id  = module.eks.cluster_security_group_id
  kms_key_arn               = local.kms_key_arn
  backup_retention_days     = 7
  backup_region_kms_key_arn = data.aws_kms_alias.backup_region.target_key_arn
  deletion_protection       = false
  # Rebuilt from nothing every session: no final snapshot, no retained backups (ADR 0066).
  keep_backups_on_delete = false
}

module "valkey" {
  source                   = "../../modules/valkey"
  name                     = local.name
  environment              = local.environment
  node_type                = var.valkey_node_type
  vpc_id                   = module.network.vpc_id
  private_subnet_ids       = module.network.private_subnet_ids
  client_security_group_id = module.eks.cluster_security_group_id
  kms_key_arn              = local.kms_key_arn
  recovery_window_days     = 0
}

# The application's secrets and External Secrets' read-only role (ADR 0060).
module "app_secrets" {
  source       = "../../modules/app-secrets"
  name         = local.name
  environment  = local.environment
  kms_key_arn  = local.kms_key_arn
  cluster_name = module.eks.cluster_name
  readable_secret_arns = concat(values(module.rds.master_secret_arns), [module.valkey.gateway_secret_arn],
  [for secret in data.aws_secretsmanager_secret.filled_by_hand : secret.arn])
  recovery_window_days = 0
}

module "backup" {
  source = "../../modules/backup"

  name               = local.name
  primary_vault_name = "${local.name}-primary"
  copy_vault_arn     = "arn:${data.aws_partition.current.partition}:backup:${var.backup_region}:${data.aws_caller_identity.current.account_id}:backup-vault:${local.name}-copy"
  rds_instance_arns  = values(module.rds.arns)
  # A session lasts hours, so the plan's 01:00 and 03:00 schedules never run during one: the session plan starts
  # each backup it needs on demand (docs/chaos/cloud-sessions.md). Retention within the vaults' lock, 7 to 35 days.
  continuous_retention_days = 7
  snapshot_retention_days   = 14
  backup_account_vault_arn  = local.backup_account_vault_arn
}

module "edge" {
  source                    = "../../modules/edge"
  name                      = local.name
  environment               = local.environment
  zone_name                 = var.dns_zone
  zone_id                   = data.aws_route53_zone.standing.zone_id
  certificate_arn           = data.aws_acm_certificate.standing.arn
  carrier_source_cidrs      = var.carrier_source_cidrs
  vpc_id                    = module.network.vpc_id
  public_subnet_ids         = module.network.public_subnet_ids
  targets_security_group_id = module.eks.cluster_security_group_id
}

# The load balancer controller's Pod Identity role: it binds the gateway's pods to the target group (ADR 0057).
module "edge_controllers" {
  source       = "../../modules/edge-controllers"
  name         = local.name
  cluster_name = module.eks.cluster_name
}

# CloudWatch alarms for what only AWS sees, to the standing alerts topic (ADRs 0065, 0066).
module "alarms" {
  source                      = "../../modules/alarms"
  name                        = local.name
  region                      = var.region
  alerts_topic_arn            = data.aws_sns_topic.alerts.arn
  databases                   = toset(keys(var.databases))
  valkey_replication_group_id = module.valkey.replication_group_id
  load_balancer_arn_suffix    = module.edge.load_balancer_arn_suffix
  target_group_arn_suffix     = module.edge.target_group_arn_suffix
  web_acl_name                = module.edge.web_acl_name
  nat_gateway_id              = module.network.nat_gateway_id
}
