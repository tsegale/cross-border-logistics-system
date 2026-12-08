# FreightFlow staging in eu-central-1 across three zones (Phase 8). Production is laid out beside it, not applied.

locals {
  environment = "staging"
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

module "kms" {
  source = "../../modules/kms"
  name   = local.environment
  region = var.region
  # The backup account's id, from its vault's ARN: it copies recovery points this key encrypts (ADR 0056).
  shared_with_account_ids = local.backup_account_vault_arn == null ? [] : [split(":", local.backup_account_vault_arn)[4]]
}

module "kms_backup_region" {
  source    = "../../modules/kms"
  providers = { aws = aws.backup_region }
  name      = "${local.environment}-backup"
  region    = var.backup_region
}

module "network" {
  source       = "../../modules/network"
  name         = local.name
  environment  = local.environment
  region       = var.region
  cidr         = var.vpc_cidr
  cluster_name = local.name
  kms_key_arn  = module.kms.key_arn
}

module "eks" {
  source               = "../../modules/eks"
  name                 = local.name
  region               = var.region
  kubernetes_version   = var.kubernetes_version
  vpc_id               = module.network.vpc_id
  private_subnet_ids   = module.network.private_subnet_ids
  kms_key_arn          = module.kms.key_arn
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
  kms_key_arn               = module.kms.key_arn
  backup_retention_days     = 7
  backup_region_kms_key_arn = module.kms_backup_region.key_arn
  deletion_protection       = false
}

module "valkey" {
  source                   = "../../modules/valkey"
  name                     = local.name
  environment              = local.environment
  node_type                = var.valkey_node_type
  vpc_id                   = module.network.vpc_id
  private_subnet_ids       = module.network.private_subnet_ids
  client_security_group_id = module.eks.cluster_security_group_id
  kms_key_arn              = module.kms.key_arn
}

# The application's secrets and External Secrets' read-only role (ADR 0060).
module "app_secrets" {
  source               = "../../modules/app-secrets"
  name                 = local.name
  environment          = local.environment
  kms_key_arn          = module.kms.key_arn
  cluster_name         = module.eks.cluster_name
  readable_secret_arns = concat(values(module.rds.master_secret_arns), [module.valkey.gateway_secret_arn])
}

module "backup" {
  source    = "../../modules/backup"
  providers = { aws = aws, aws.backup_region = aws.backup_region }

  name                      = local.name
  kms_key_arn               = module.kms.key_arn
  backup_region_kms_key_arn = module.kms_backup_region.key_arn
  rds_instance_arns         = values(module.rds.arns)
  continuous_retention_days = 7
  snapshot_retention_days   = 14
  # A locked recovery point outlives a teardown until its own lifecycle ends (7 days continuous, 14 the snapshots),
  # and its vault with it (docs/deployment.md, step 8). Jobs retaining less than min_retention_days fail.
  min_retention_days       = 7
  max_retention_days       = 35
  backup_account_vault_arn = local.backup_account_vault_arn
}

module "edge" {
  source                    = "../../modules/edge"
  name                      = local.name
  environment               = local.environment
  zone_name                 = var.dns_zone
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

# CloudWatch alarms for what only AWS sees, mailed to the budget's addresses (ADR 0065).
module "alarms" {
  source                      = "../../modules/alarms"
  name                        = local.name
  region                      = var.region
  kms_key_arn                 = module.kms.key_arn
  emails                      = var.budget_emails
  databases                   = toset(keys(var.databases))
  valkey_replication_group_id = module.valkey.replication_group_id
  load_balancer_arn_suffix    = module.edge.load_balancer_arn_suffix
  target_group_arn_suffix     = module.edge.target_group_arn_suffix
  web_acl_name                = module.edge.web_acl_name
  nat_gateway_id              = module.network.nat_gateway_id
}

module "budget" {
  source            = "../../modules/budget"
  name              = local.name
  environment       = local.environment
  monthly_limit_usd = var.monthly_budget_usd
  emails            = var.budget_emails
}
