# What only AWS sees, alarmed in CloudWatch (section 4, ADR 0065): the databases, the cache, the load balancer and its
# targets, the WAF, the NAT gateway, and failed backups. Everything the services report about themselves is Prometheus'
# (the same rules as on the laptop); these are the parts no pod can measure. Every alarm goes to one SNS topic,
# encrypted with the environment's key, mailed to the owner (the subscription is confirmed by a link in the first mail).

locals {
  rds_instances  = { for db in var.databases : db => "${var.name}-${db}" }
  valkey_members = [for i in range(1, var.valkey_nodes + 1) : format("%s-%03d", var.valkey_replication_group_id, i)]
}

resource "aws_sns_topic" "alerts" {
  name              = "${var.name}-alerts"
  kms_master_key_id = var.kms_key_arn
}

# By position, not by address: the addresses are sensitive and would otherwise name the resources in every plan. Only
# how many there are is revealed.
resource "aws_sns_topic_subscription" "email" {
  count     = nonsensitive(length(var.emails))
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.emails[count.index]
}

data "aws_iam_policy_document" "alerts" {
  statement {
    sid     = "CloudWatchAndEventBridgeOfThisAccount"
    actions = ["sns:Publish"]
    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com", "events.amazonaws.com"]
    }
    resources = [aws_sns_topic.alerts.arn]
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

data "aws_caller_identity" "current" {}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts.json
}

# --- RDS, per database ----------------------------------------------------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "rds_cpu" {
  for_each            = local.rds_instances
  alarm_name          = "${each.value}-cpu"
  alarm_description   = "RDS ${each.key}: CPU above 80 % for 15 minutes (docs/runbooks/cloud-alarms.md)"
  namespace           = "AWS/RDS"
  metric_name         = "CPUUtilization"
  dimensions          = { DBInstanceIdentifier = each.value }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 3
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "rds_storage" {
  for_each            = local.rds_instances
  alarm_name          = "${each.value}-free-storage"
  alarm_description   = "RDS ${each.key}: under 2 GiB free; storage autoscaling should already be growing it"
  namespace           = "AWS/RDS"
  metric_name         = "FreeStorageSpace"
  dimensions          = { DBInstanceIdentifier = each.value }
  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 2147483648
  comparison_operator = "LessThanThreshold"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "rds_memory" {
  for_each            = local.rds_instances
  alarm_name          = "${each.value}-freeable-memory"
  alarm_description   = "RDS ${each.key}: under 128 MiB freeable for 15 minutes"
  namespace           = "AWS/RDS"
  metric_name         = "FreeableMemory"
  dimensions          = { DBInstanceIdentifier = each.value }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 3
  threshold           = 134217728
  comparison_operator = "LessThanThreshold"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

# The connection budget (ADR 0063): the services at their ceilings need up to 114 of the 200 this environment allows
# per database; past 180 the budget is being spent by something it does not count.
resource "aws_cloudwatch_metric_alarm" "rds_connections" {
  for_each            = local.rds_instances
  alarm_name          = "${each.value}-connections"
  alarm_description   = "RDS ${each.key}: over ${var.connection_alarm} connections (budget, ADR 0063)"
  namespace           = "AWS/RDS"
  metric_name         = "DatabaseConnections"
  dimensions          = { DBInstanceIdentifier = each.value }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 5
  threshold           = var.connection_alarm
  comparison_operator = "GreaterThanThreshold"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

# --- ElastiCache for Valkey, per node ------------------------------------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "valkey_cpu" {
  for_each            = toset(local.valkey_members)
  alarm_name          = "${each.value}-engine-cpu"
  alarm_description   = "Valkey ${each.value}: engine CPU above 80 % for 15 minutes (the rate limiter's script)"
  namespace           = "AWS/ElastiCache"
  metric_name         = "EngineCPUUtilization"
  dimensions          = { CacheClusterId = each.value }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 3
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "valkey_memory" {
  for_each            = toset(local.valkey_members)
  alarm_name          = "${each.value}-memory"
  alarm_description   = "Valkey ${each.value}: over 80 % of its memory used"
  namespace           = "AWS/ElastiCache"
  metric_name         = "DatabaseMemoryUsagePercentage"
  dimensions          = { CacheClusterId = each.value }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 2
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

# --- The load balancer and its targets ------------------------------------------------------------------------------

# Errors the balancer itself answers (no healthy target, a target that reset the connection): the gateway never saw
# these requests, so its own SLOs cannot count them.
resource "aws_cloudwatch_metric_alarm" "alb_5xx" {
  alarm_name          = "${var.name}-alb-5xx"
  alarm_description   = "The load balancer answered over 10 requests with its own 5xx in 5 minutes"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HTTPCode_ELB_5XX_Count"
  dimensions          = { LoadBalancer = var.load_balancer_arn_suffix }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 10
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "alb_no_healthy_target" {
  alarm_name          = "${var.name}-gateway-no-healthy-target"
  alarm_description   = "No healthy gateway pod behind the load balancer for 3 minutes: the API is down"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HealthyHostCount"
  dimensions          = { LoadBalancer = var.load_balancer_arn_suffix, TargetGroup = var.target_group_arn_suffix }
  statistic           = "Minimum"
  period              = 60
  evaluation_periods  = 3
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "alb_unhealthy_target" {
  alarm_name          = "${var.name}-gateway-unhealthy-target"
  alarm_description   = "A gateway pod failed the load balancer's health check for 5 minutes"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "UnHealthyHostCount"
  dimensions          = { LoadBalancer = var.load_balancer_arn_suffix, TargetGroup = var.target_group_arn_suffix }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 5
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "alb_latency" {
  alarm_name          = "${var.name}-gateway-p95-latency"
  alarm_description   = "p95 time to the gateway's first byte over 1 s for 15 minutes, as the balancer measures it"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "TargetResponseTime"
  dimensions          = { LoadBalancer = var.load_balancer_arn_suffix }
  extended_statistic  = "p95"
  period              = 300
  evaluation_periods  = 3
  threshold           = 1
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

# --- WAF: a burst of blocked requests is an attack in progress (or a rule blocking real customers) --------------------

resource "aws_cloudwatch_metric_alarm" "waf_blocked" {
  alarm_name          = "${var.name}-waf-blocked"
  alarm_description   = "The WAF blocked over ${var.waf_blocked_alarm} requests in 5 minutes"
  namespace           = "AWS/WAFV2"
  metric_name         = "BlockedRequests"
  dimensions          = { WebACL = var.web_acl_name, Region = var.region, Rule = "ALL" }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = var.waf_blocked_alarm
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

# --- NAT gateway: the services' only way to the ECB, the Bank of Namibia, SES and image pulls -----------------------

resource "aws_cloudwatch_metric_alarm" "nat_ports" {
  alarm_name          = "${var.name}-nat-port-allocation"
  alarm_description   = "The NAT gateway could not allocate a source port: outbound connections are failing"
  namespace           = "AWS/NATGateway"
  metric_name         = "ErrorPortAllocation"
  dimensions          = { NatGatewayId = var.nat_gateway_id }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

# --- AWS Backup: a job that failed, aborted or expired (ADR 0056) --------------------------------------------------

resource "aws_cloudwatch_event_rule" "backup_failed" {
  name        = "${var.name}-backup-failed"
  description = "A backup or copy job of this account that did not complete"
  event_pattern = jsonencode({
    source        = ["aws.backup"]
    "detail-type" = ["Backup Job State Change", "Copy Job State Change"]
    detail        = { state = ["FAILED", "ABORTED", "EXPIRED"] }
  })
}

resource "aws_cloudwatch_event_target" "backup_failed" {
  rule = aws_cloudwatch_event_rule.backup_failed.name
  arn  = aws_sns_topic.alerts.arn
}
