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
