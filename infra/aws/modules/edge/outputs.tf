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
