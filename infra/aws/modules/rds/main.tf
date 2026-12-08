# RDS for PostgreSQL 17 (ADR 0051): a Multi-AZ instance per database, encrypted with the environment's key, TLS forced,
# the master password managed by RDS in Secrets Manager (never in OpenTofu's state), automated backups replicated to
# a second region for point-in-time restore there.

terraform {
  required_version = "~> 1.13"
  required_providers {
    aws = {
      source                = "hashicorp/aws"
      version               = "~> 6.74"
      configuration_aliases = [aws.backup_region]
    }
  }
}

resource "aws_db_subnet_group" "this" {
  name       = "${var.name}-postgres"
  subnet_ids = var.private_subnet_ids
}

resource "aws_security_group" "postgres" {
  name        = "${var.name}-postgres"
  description = "PostgreSQL from the cluster pods and nodes only"
  vpc_id      = var.vpc_id
  tags        = { Name = "${var.name}-postgres" }
}

resource "aws_vpc_security_group_ingress_rule" "from_cluster" {
  security_group_id            = aws_security_group.postgres.id
  referenced_security_group_id = var.client_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  description                  = "EKS cluster security group"
}

resource "aws_db_parameter_group" "postgres17" {
  name   = "${var.name}-postgres17"
  family = "postgres17"

  # TLS on every connection (ADR 0040). The default is already 1 from PostgreSQL 15; set here so nobody relies on it.
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
  parameter {
    name  = "ssl_min_protocol_version"
    value = "TLSv1.2"
  }
  # As on the laptop: what a slow statement or a lock wait looks like in the logs.
  parameter {
    name  = "log_min_duration_statement"
    value = "500"
  }
  parameter {
    name  = "log_lock_waits"
    value = "1"
  }
  parameter {
    name  = "log_connections"
    value = "1"
  }
  parameter {
    name  = "log_disconnections"
    value = "1"
  }
}

# The log groups RDS exports to, made here rather than by RDS: one RDS makes itself never expires and outlives the
# instance, so every rebuilt environment would leave one behind (ADR 0066). Made first, deleted last.
resource "aws_cloudwatch_log_group" "postgresql" {
  for_each          = var.databases
  name              = "/aws/rds/instance/${var.name}-${each.key}/postgresql"
  retention_in_days = 30
  kms_key_id        = var.kms_key_arn
}

resource "aws_db_instance" "this" {
  for_each   = var.databases
  depends_on = [aws_cloudwatch_log_group.postgresql]

  identifier     = "${var.name}-${each.key}"
  engine         = "postgres"
  engine_version = var.engine_version
  instance_class = each.value.instance_class
  multi_az       = var.multi_az

  db_name  = each.value.db_name
  username = "freightflow_admin"
  # RDS keeps the master password in Secrets Manager and rotates it; the database bootstrap Job reads it once to
  # create the owner, app and monitoring roles (ADR 0051), the services never.
  manage_master_user_password   = true
  master_user_secret_kms_key_id = var.kms_key_arn

  allocated_storage     = each.value.storage_gb
  max_allocated_storage = each.value.max_storage_gb
  storage_type          = "gp3"
  storage_encrypted     = true
  kms_key_id            = var.kms_key_arn

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.postgres.id]
  parameter_group_name   = aws_db_parameter_group.postgres17.name
  publicly_accessible    = false
  ca_cert_identifier     = "rds-ca-rsa2048-g1"

  backup_retention_period  = var.backup_retention_days
  backup_window            = "01:00-02:00"
  maintenance_window       = "sun:02:30-sun:03:30"
  copy_tags_to_snapshot    = true
  delete_automated_backups = !var.keep_backups_on_delete

  auto_minor_version_upgrade = true
  apply_immediately          = false

  enabled_cloudwatch_logs_exports       = ["postgresql"]
  performance_insights_enabled          = var.performance_insights
  performance_insights_kms_key_id       = var.performance_insights ? var.kms_key_arn : null
  performance_insights_retention_period = var.performance_insights ? 7 : null

  deletion_protection = var.deletion_protection
  # A final snapshot has a fixed name: an environment destroyed twice would collide on it. Staging, rebuilt every
  # session from nothing, takes none (ADR 0066); its locked vault holds the backups a session takes.
  skip_final_snapshot       = !var.keep_backups_on_delete
  final_snapshot_identifier = var.keep_backups_on_delete ? "${var.name}-${each.key}-final" : null

  tags = { "freightflow.dev/database" = each.key }
}

# Point-in-time restore in another region (ADR 0051): snapshots and transaction logs replicated there, encrypted with
# a key in that region.
resource "aws_db_instance_automated_backups_replication" "this" {
  for_each               = var.replicate_backups ? aws_db_instance.this : {}
  provider               = aws.backup_region
  source_db_instance_arn = each.value.arn
  kms_key_id             = var.backup_region_kms_key_arn
  retention_period       = var.backup_retention_days
}
