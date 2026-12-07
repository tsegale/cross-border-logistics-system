output "vpc_id" {
  value = aws_vpc.this.id
}

output "vpc_cidr" {
  value = aws_vpc.this.cidr_block
}

output "zones" {
  description = "The three availability zones, in subnet order."
  value       = local.zones
}

output "private_subnet_ids" {
  description = "Nodes, RDS, ElastiCache: one per zone."
  value       = [for zone in local.zones : aws_subnet.private[zone].id]
}

output "public_subnet_ids" {
  description = "The load balancer only: one per zone."
  value       = [for zone in local.zones : aws_subnet.public[zone].id]
}

output "nat_gateway_id" {
  description = "The regional NAT gateway, for its CloudWatch alarms (module alarms)."
  value       = aws_nat_gateway.this.id
}
