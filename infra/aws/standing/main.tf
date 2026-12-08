# What stays when staging is taken down (ADR 0066). Staging runs only in time-boxed sessions, built and destroyed the
# same day; everything here outlives them, so a session needs no step by hand: the zone (its NS records are set at
# name.com once), the certificate and the SES identity with their DNS records, the secrets an outside party issues,
# the alerts topic with its confirmed subscriptions, the environment's keys and its locked backup vaults, and the
# account's budget with the action that stops CI's applies.
# Applied by the owner with their own credentials, never by CI; never destroyed while the account is in use.

locals {
  tags = {
    environment = "standing"
    service     = "freightflow"
    owner       = var.owner
    managed-by  = "opentofu"
  }
  # The secrets keep staging's names, which External Secrets and the charts already use (ADR 0060).
  secrets_prefix = "freightflow/${var.environment}"
  # GitHub passes an unset variable as an empty string: no backup account either way.
  backup_account_vault_arn = var.backup_account_vault_arn == "" ? null : var.backup_account_vault_arn
}

data "aws_caller_identity" "current" {}

# --- The environment's keys and its locked vaults ------------------------------------------------------------------

# Staging's keys live here, not in staging: the recovery points they encrypt outlive every session, and a key deleted
# with a session would leave them unreadable 30 days later (ADR 0066). Staging reads them by alias.
module "kms" {
  source = "../modules/kms"
  name   = var.environment
  region = var.region
  # The backup account's id, from its vault's ARN: it copies recovery points this key encrypts (ADR 0056).
  shared_with_account_ids = local.backup_account_vault_arn == null ? [] : [split(":", local.backup_account_vault_arn)[4]]
}

module "kms_backup_region" {
  source    = "../modules/kms"
  providers = { aws = aws.backup_region }
  name      = "${var.environment}-backup"
  region    = var.backup_region
}

# A locked vault cannot be deleted while it holds recovery points, nor its lock after the grace time: it cannot live in
# an environment destroyed every evening (ADR 0066). Staging's backup plan writes into these by name.
module "backup_vaults" {
  source    = "../modules/backup-vaults"
  providers = { aws = aws, aws.backup_region = aws.backup_region }

  name                      = "freightflow-${var.environment}"
  kms_key_arn               = module.kms.key_arn
  backup_region_kms_key_arn = module.kms_backup_region.key_arn
  min_retention_days        = 7
  max_retention_days        = 35
}

# --- DNS: delegated once ---------------------------------------------------------------------------------------------

resource "aws_route53_zone" "this" {
  name    = var.zone_name
  comment = "FreightFlow ${var.environment}: delegated from the parent domain's DNS once (docs/deployment.md)"
}

# Only the parent zone's CAA would bind issuers for names under it; this zone says only Amazon may issue for it.
resource "aws_route53_record" "caa" {
  zone_id = aws_route53_zone.this.zone_id
  name    = var.zone_name
  type    = "CAA"
  ttl     = 3600
  records = ["0 issue \"amazon.com\"", "0 issuewild \"amazon.com\""]
}

# The ALB's certificate. ACM renews a certificate only while it is associated with a resource, and issues them for
# 198 days: between sessions nothing uses it, so staging's bring-up refuses one with less than 14 days left, and
# `tofu apply -replace=aws_acm_certificate.this` here issues a new one (docs/deployment.md, step 2).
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
# records at name.com, the second apply waits here (docs/deployment.md).
resource "aws_acm_certificate_validation" "this" {
  certificate_arn         = aws_acm_certificate.this.arn
  validation_record_fqdns = [for record in aws_route53_record.validation : record.fqdn]
}

# The zone as an Amazon SES identity (ADR 0065): alerts and notification-service's emails go out from addresses under
# it, signed with Easy DKIM. Verified once; production access, once granted, stays with the account.
resource "aws_sesv2_email_identity" "zone" {
  email_identity = var.zone_name
}

resource "aws_route53_record" "dkim" {
  count   = 3
  zone_id = aws_route53_zone.this.zone_id
  name    = "${aws_sesv2_email_identity.zone.dkim_signing_attributes[0].tokens[count.index]}._domainkey.${var.zone_name}"
  type    = "CNAME"
  ttl     = 1800
  records = ["${aws_sesv2_email_identity.zone.dkim_signing_attributes[0].tokens[count.index]}.dkim.amazonses.com"]
}

# --- Secrets an outside party issues: filled by hand once --------------------------------------------------------

# {"username": "...", "password": "..."}: SES's SMTP credentials for the zone's identity.
resource "aws_secretsmanager_secret" "smtp" {
  name       = "${local.secrets_prefix}/smtp"
  kms_key_id = module.kms.key_arn
}

# {"to": "..."}: where Alertmanager sends alerts (ADR 0065), a person's address, so never in git.
resource "aws_secretsmanager_secret" "alerting" {
  name       = "${local.secrets_prefix}/alerting"
  kms_key_id = module.kms.key_arn
}

# {"secret": "..."}: the Notification-Signature key agreed with the carrier (ADR 0037).
resource "aws_secretsmanager_secret" "dcsa_carrier" {
  name       = "${local.secrets_prefix}/dcsa/carrier-kalahari-freight"
  kms_key_id = module.kms.key_arn
}

# --- The alerts topic: confirmed once ---------------------------------------------------------------------------

resource "aws_sns_topic" "alerts" {
  name              = "freightflow-${var.environment}-alerts"
  kms_master_key_id = module.kms.key_arn
}

# By position, not by address: the addresses are sensitive and would otherwise name the resources in every plan.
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

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts.json
}

# --- The budget, and the hard stop ----------------------------------------------------------------------------------

# The whole account's cost, not one tag's: the account is FreightFlow's alone, and a filter on a cost allocation tag
# would miss what is untagged (data transfer, anything a controller makes) and anything before the tag is activated.
resource "aws_budgets_budget" "account" {
  name         = "freightflow-account"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  dynamic "notification" {
    for_each = toset([50, 80, 100])
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = var.emails
    }
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = var.emails
  }
}

# At 100 % actually spent, AWS Budgets attaches this to CI's apply role: no further apply, so no session can start and
# nothing more is created. The teardown role (freightflow-ci-teardown) is not stopped, so the 22:00 teardown still
# runs. Budgets sees actual cost up to three times a day, 8 to 12 hours apart, so the stop can lag the spending by
# that much; the nightly teardown is the first control, this the backstop. Lifted by the owner only: reverse the
# action in the Budgets console.
data "aws_iam_policy_document" "stop_applies" {
  statement {
    sid       = "BudgetExhausted"
    effect    = "Deny"
    actions   = ["*"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "stop_applies" {
  name        = "freightflow-budget-stop-applies"
  description = "Attached to freightflow-ci-apply by AWS Budgets at 100 % of the monthly budget (ADR 0066)"
  policy      = data.aws_iam_policy_document.stop_applies.json
}

data "aws_iam_role" "apply" {
  name = var.apply_role_name
}

data "aws_iam_policy_document" "budget_actions_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["budgets.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "budget_actions" {
  name               = "freightflow-budget-actions"
  description        = "AWS Budgets attaches the stop policy to the apply role with it (ADR 0066)"
  assume_role_policy = data.aws_iam_policy_document.budget_actions_trust.json
}

# Only that policy, only on that role.
data "aws_iam_policy_document" "budget_actions" {
  statement {
    actions   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
    resources = [data.aws_iam_role.apply.arn]
    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values   = [aws_iam_policy.stop_applies.arn]
    }
  }
}

resource "aws_iam_role_policy" "budget_actions" {
  name   = "attach-the-stop"
  role   = aws_iam_role.budget_actions.id
  policy = data.aws_iam_policy_document.budget_actions.json
}

resource "aws_budgets_budget_action" "stop_applies" {
  budget_name        = aws_budgets_budget.account.name
  action_type        = "APPLY_IAM_POLICY"
  approval_model     = "AUTOMATIC"
  notification_type  = "ACTUAL"
  execution_role_arn = aws_iam_role.budget_actions.arn

  action_threshold {
    action_threshold_type  = "PERCENTAGE"
    action_threshold_value = 100
  }

  definition {
    iam_action_definition {
      policy_arn = aws_iam_policy.stop_applies.arn
      roles      = [data.aws_iam_role.apply.name]
    }
  }

  dynamic "subscriber" {
    for_each = range(nonsensitive(length(var.emails)))
    content {
      address           = var.emails[subscriber.value]
      subscription_type = "EMAIL"
    }
  }
}
