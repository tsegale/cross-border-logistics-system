# The gateway's public load balancer (ADR 0057, revised 2026-12-04): owned here, not created from an Ingress, so its
# ARN and dimensions are known to the alarms (module alarms), Infracost prices it, a cluster teardown cannot leave it
# behind, and the DNS record is a plain alias in this zone. In the cluster, the AWS Load Balancer Controller only binds
# the gateway's pods to the target group below (a TargetGroupBinding, deploy/charts/api-gateway).

resource "aws_security_group" "alb" {
  name        = "${var.name}-alb"
  description = "The public load balancer: HTTPS and the HTTP redirect from anywhere, to the gateway pods only"
  vpc_id      = var.vpc_id
  tags        = { Name = "${var.name}-alb" }
}

resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  security_group_id = aws_security_group.alb.id
  description       = "HTTPS from anywhere"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  security_group_id = aws_security_group.alb.id
  description       = "HTTP from anywhere, answered with a redirect to HTTPS"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

# To the gateway's pods (target type ip: pods have VPC addresses), on its port and its management port, nothing else.
resource "aws_vpc_security_group_egress_rule" "alb_to_gateway" {
  for_each                     = toset(["8080", "8085"])
  security_group_id            = aws_security_group.alb.id
  description                  = "To the gateway pods on ${each.key}"
  referenced_security_group_id = var.targets_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = tonumber(each.key)
  to_port                      = tonumber(each.key)
}

# And the pods admit it: the cluster security group (which the nodes and so the pods carry) takes the balancer's
# traffic on the same two ports. The gateway's NetworkPolicy narrows it further to the public subnets.
resource "aws_vpc_security_group_ingress_rule" "gateway_from_alb" {
  for_each                     = toset(["8080", "8085"])
  security_group_id            = var.targets_security_group_id
  description                  = "From the public load balancer on ${each.key}"
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = tonumber(each.key)
  to_port                      = tonumber(each.key)
}

resource "aws_lb" "gateway" {
  name                       = var.name
  load_balancer_type         = "application"
  internal                   = false
  ip_address_type            = "ipv4"
  subnets                    = var.public_subnet_ids
  security_groups            = [aws_security_group.alb.id]
  drop_invalid_header_fields = true
  # X-Forwarded-For appended to, so its last entry is the client (the gateway's ClientAddress); idle timeout above the
  # gateway's 15 s response timeout.
  xff_header_processing_mode = "append"
  idle_timeout               = 60
  enable_deletion_protection = var.deletion_protection
}

resource "aws_lb_target_group" "gateway" {
  name        = "${var.name}-gateway"
  target_type = "ip"
  vpc_id      = var.vpc_id
  port        = 8080
  # The gateway takes HTTPS only (ADR 0039); the balancer does not check its internal certificate, the hop is still
  # encrypted.
  protocol = "HTTPS"
  # Longer than the pods' preStop sleep, so a pod leaving the target group finishes what it was given.
  deregistration_delay = 30
  health_check {
    protocol            = "HTTPS"
    port                = "8085"
    path                = "/actuator/health/readiness"
    matcher             = "200"
    interval            = 10
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.gateway.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09"
  certificate_arn   = aws_acm_certificate_validation.this.certificate_arn
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.gateway.arn
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.gateway.arn
  port              = 80
  protocol          = "HTTP"
  default_action {
    type = "redirect"
    redirect {
      protocol    = "HTTPS"
      port        = "443"
      status_code = "HTTP_301"
    }
  }
}

resource "aws_wafv2_web_acl_association" "gateway" {
  resource_arn = aws_lb.gateway.arn
  web_acl_arn  = aws_wafv2_web_acl.this.arn
}

# api.<zone>: the one public host, the API and Keycloak behind the gateway (ADR 0060).
resource "aws_route53_record" "api" {
  zone_id = aws_route53_zone.this.zone_id
  name    = "api.${var.zone_name}"
  type    = "A"
  alias {
    name                   = aws_lb.gateway.dns_name
    zone_id                = aws_lb.gateway.zone_id
    evaluate_target_health = true
  }
}
