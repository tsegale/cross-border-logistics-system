# ElastiCache for Valkey (ADR 0055): the gateway's rate limiter. A primary and a replica in another zone with automatic
# failover, encrypted at rest and in transit, the gateway authenticating as its own user.

resource "aws_elasticache_subnet_group" "this" {
  name       = "${var.name}-valkey"
  subnet_ids = var.private_subnet_ids
}

resource "aws_security_group" "valkey" {
  name        = "${var.name}-valkey"
  description = "Valkey from the cluster only"
  vpc_id      = var.vpc_id
  tags        = { Name = "${var.name}-valkey" }
}

resource "aws_vpc_security_group_ingress_rule" "from_cluster" {
  security_group_id            = aws_security_group.valkey.id
  referenced_security_group_id = var.client_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 6379
  to_port                      = 6379
  description                  = "EKS cluster security group"
}

# The gateway's password: generated here, kept in Secrets Manager, synced into the cluster by External Secrets. An
# ephemeral value written only through write-only arguments, to the secret and to the user in the same apply (one
# password_version for both): it is in neither the state nor a plan (ADR 0064).
ephemeral "random_password" "gateway" {
  length  = 40
  special = false
}

resource "aws_secretsmanager_secret" "gateway" {
  name       = "freightflow/${var.environment}/valkey/api-gateway"
  kms_key_id = var.kms_key_arn
  # 0 deletes it at once, so an environment rebuilt the same day can create the name again (ADR 0066).
  recovery_window_in_days = var.recovery_window_days
}

resource "aws_secretsmanager_secret_version" "gateway" {
  secret_id                = aws_secretsmanager_secret.gateway.id
  secret_string_wo         = ephemeral.random_password.gateway.result
  secret_string_wo_version = var.password_version
}

# The default user is disabled: nobody connects without a named user.
resource "aws_elasticache_user" "default" {
  user_id       = "${var.name}-default"
  user_name     = "default"
  engine        = "valkey"
  access_string = "off -@all"
  authentication_mode {
    type = "no-password-required"
  }
}

# What the gateway does: RedisRateLimiter's script on its `request_rate_limiter.{id}.*` keys (the script also calls
# TIME), the warm-up's PING, Spring Boot's health check (INFO) and Lettuce's connection commands (HELLO, CLIENT
# SETNAME); nothing administrative. RateLimitAuthTest runs the gateway against exactly this ACL.
resource "aws_elasticache_user" "gateway" {
  user_id       = "${var.name}-api-gateway"
  user_name     = "api-gateway"
  engine        = "valkey"
  access_string = "on ~request_rate_limiter.* +@read +@write +@scripting +@connection +info +time -@dangerous"
  # Password authentication, write-only (it conflicts with an authentication_mode block, which would store it).
  passwords_wo         = ephemeral.random_password.gateway.result
  passwords_wo_version = var.password_version
}

resource "aws_elasticache_user_group" "this" {
  user_group_id = "${var.name}-valkey"
  engine        = "valkey"
  user_ids      = [aws_elasticache_user.default.user_id, aws_elasticache_user.gateway.user_id]
}

resource "aws_elasticache_replication_group" "this" {
  replication_group_id = "${var.name}-valkey"
  description          = "FreightFlow ${var.environment}: the gateway rate limiter (ADR 0055)"
  engine               = "valkey"
  engine_version       = var.engine_version
  node_type            = var.node_type
  num_cache_clusters   = 2
  port                 = 6379

  automatic_failover_enabled = true
  multi_az_enabled           = true

  subnet_group_name  = aws_elasticache_subnet_group.this.name
  security_group_ids = [aws_security_group.valkey.id]

  at_rest_encryption_enabled = true
  kms_key_id                 = var.kms_key_arn
  transit_encryption_enabled = true
  transit_encryption_mode    = "required"
  user_group_ids             = [aws_elasticache_user_group.this.user_group_id]

  snapshot_retention_limit   = 1
  snapshot_window            = "03:00-04:00"
  maintenance_window         = "sun:04:30-sun:05:30"
  auto_minor_version_upgrade = true
  apply_immediately          = false
}
