output "zone_id" {
  value = aws_route53_zone.this.zone_id
}

output "name_servers" {
  description = "The NS records to add at the parent domain's registrar (name.com)."
  value       = aws_route53_zone.this.name_servers
}

output "certificate_arn" {
  description = "For the gateway Ingress's alb.ingress.kubernetes.io/certificate-arn."
  value       = aws_acm_certificate_validation.this.certificate_arn
}

output "web_acl_arn" {
  description = "For the gateway Ingress's alb.ingress.kubernetes.io/wafv2-acl-arn."
  value       = aws_wafv2_web_acl.this.arn
}

output "target_group_arn" {
  description = "For the gateway's TargetGroupBinding (deploy/environments/<env>/aws.yaml)."
  value       = aws_lb_target_group.gateway.arn
}

output "load_balancer_arn_suffix" {
  description = "The LoadBalancer dimension of its CloudWatch metrics (module alarms)."
  value       = aws_lb.gateway.arn_suffix
}

output "target_group_arn_suffix" {
  description = "The TargetGroup dimension of its CloudWatch metrics (module alarms)."
  value       = aws_lb_target_group.gateway.arn_suffix
}

output "web_acl_name" {
  value = aws_wafv2_web_acl.this.name
}
