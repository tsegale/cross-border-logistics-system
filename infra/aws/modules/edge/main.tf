# The public edge (ADR 0057): a Route 53 zone delegated from the owner's domain, an ACM certificate for it, and the WAF
# web ACL the load balancer is associated with (the AWS Load Balancer Controller creates the ALB from the gateway's
# Ingress and attaches both by ARN).

resource "aws_route53_zone" "this" {
  name    = var.zone_name
  comment = "FreightFlow ${var.environment}: delegated from the parent domain's DNS (docs/deployment.md)"
}

resource "aws_acm_certificate" "this" {
  domain_name               = var.zone_name
  subject_alternative_names = ["*.${var.zone_name}"]
  validation_method         = "DNS"
  key_algorithm             = "EC_prime256v1"
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "validation" {
  for_each = {
    for option in aws_acm_certificate.this.domain_validation_options : option.domain_name => option
  }
  zone_id         = aws_route53_zone.this.zone_id
  name            = each.value.resource_record_name
  type            = each.value.resource_record_type
  records         = [each.value.resource_record_value]
  ttl             = 300
  allow_overwrite = true
}

# Completes only once the parent domain delegates the zone: the first apply creates the zone, the owner adds its NS
# records at the registrar, the second apply waits here (docs/deployment.md).
resource "aws_acm_certificate_validation" "this" {
  certificate_arn         = aws_acm_certificate.this.arn
  validation_record_fqdns = [for record in aws_route53_record.validation : record.fqdn]
}

# Only the parent zone's CAA would bind issuers for names under it; this zone says only Amazon may issue for it.
resource "aws_route53_record" "caa" {
  zone_id = aws_route53_zone.this.zone_id
  name    = var.zone_name
  type    = "CAA"
  ttl     = 3600
  records = ["0 issue \"amazon.com\"", "0 issuewild \"amazon.com\""]
}

# --- WAF ------------------------------------------------------------------------------------------------------------

resource "aws_wafv2_ip_set" "carriers" {
  count              = length(var.carrier_source_cidrs) > 0 ? 1 : 0
  name               = "${var.name}-carriers"
  description        = "Addresses the carriers' DCSA notifications come from (ADR 0057)"
  scope              = "REGIONAL"
  ip_address_version = "IPV4"
  addresses          = var.carrier_source_cidrs
}

resource "aws_cloudwatch_log_group" "waf" {
  # WAF requires its log groups' names to start with aws-waf-logs-.
  name              = "aws-waf-logs-${var.name}"
  retention_in_days = 30
}

resource "aws_wafv2_web_acl" "this" {
  name        = var.name
  description = "FreightFlow ${var.environment}: in front of the gateway's load balancer"
  scope       = "REGIONAL"

  default_action {
    allow {}
  }

  # Requests from addresses AWS's threat intelligence lists as malicious.
  rule {
    name     = "aws-ip-reputation"
    priority = 0
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesAmazonIpReputationList"
      }
    }
    visibility_config {
      sampled_requests_enabled   = true
      cloudwatch_metrics_enabled = true
      metric_name                = "aws-ip-reputation"
    }
  }

  # The common rule set, except its 8 KB body limit: the gateway allows 1 MB bodies and 256 KB webhooks, each with
  # its own limit and test (ADR 0042), so that rule only counts.
  rule {
    name     = "aws-common"
    priority = 1
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesCommonRuleSet"
        rule_action_override {
          name = "SizeRestrictions_BODY"
          action_to_use {
            count {}
          }
        }
      }
    }
    visibility_config {
      sampled_requests_enabled   = true
      cloudwatch_metrics_enabled = true
      metric_name                = "aws-common"
    }
  }

  rule {
    name     = "aws-known-bad-inputs"
    priority = 2
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesKnownBadInputsRuleSet"
      }
    }
    visibility_config {
      sampled_requests_enabled   = true
      cloudwatch_metrics_enabled = true
      metric_name                = "aws-known-bad-inputs"
    }
  }

  # Carrier notifications only from the carriers' published addresses, when they are known: a distributed flood can
  # otherwise still spend one carrier's shared budget at the gateway (Phase 7's gap).
  dynamic "rule" {
    for_each = aws_wafv2_ip_set.carriers
    content {
      name     = "carriers-from-their-addresses"
      priority = 3
      action {
        block {}
      }
      statement {
        and_statement {
          statement {
            byte_match_statement {
              search_string         = "/api/v1/dcsa/notifications/"
              positional_constraint = "STARTS_WITH"
              field_to_match {
                uri_path {}
              }
              text_transformation {
                priority = 0
                type     = "NONE"
              }
            }
          }
          statement {
            not_statement {
              statement {
                ip_set_reference_statement {
                  arn = rule.value.arn
                }
              }
            }
          }
        }
      }
      visibility_config {
        sampled_requests_enabled   = true
        cloudwatch_metrics_enabled = true
        metric_name                = "carriers-from-their-addresses"
      }
    }
  }

  # Per source address, on the webhooks: far below the general limit, since a carrier sends a few events a minute.
  rule {
    name     = "rate-carrier-webhooks"
    priority = 4
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit                 = var.webhook_rate_limit
        evaluation_window_sec = 300
        aggregate_key_type    = "IP"
        scope_down_statement {
          byte_match_statement {
            search_string         = "/api/v1/dcsa/notifications/"
            positional_constraint = "STARTS_WITH"
            field_to_match {
              uri_path {}
            }
            text_transformation {
              priority = 0
              type     = "NONE"
            }
          }
        }
      }
    }
    visibility_config {
      sampled_requests_enabled   = true
      cloudwatch_metrics_enabled = true
      metric_name                = "rate-carrier-webhooks"
    }
  }

  # Per source address, everything: a ceiling well above any one client, under the gateway's per-caller budgets.
  rule {
    name     = "rate-per-address"
    priority = 5
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit                 = var.address_rate_limit
        evaluation_window_sec = 300
        aggregate_key_type    = "IP"
      }
    }
    visibility_config {
      sampled_requests_enabled   = true
      cloudwatch_metrics_enabled = true
      metric_name                = "rate-per-address"
    }
  }

  visibility_config {
    sampled_requests_enabled   = true
    cloudwatch_metrics_enabled = true
    metric_name                = var.name
  }
}

resource "aws_wafv2_web_acl_logging_configuration" "this" {
  resource_arn            = aws_wafv2_web_acl.this.arn
  log_destination_configs = [aws_cloudwatch_log_group.waf.arn]
  # Tokens and cookies never reach the logs.
  redacted_fields {
    single_header {
      name = "authorization"
    }
  }
  redacted_fields {
    single_header {
      name = "cookie"
    }
  }
}
