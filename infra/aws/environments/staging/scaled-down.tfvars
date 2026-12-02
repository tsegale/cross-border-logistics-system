# Staging scaled down (docs/benchmarks/cloud-cost.md): what to apply when cost matters more than staging matching
# production. Still three zones, still every service; what goes:
# - one Single-AZ RDS instance holding the four databases (database per service stays: four databases, four owners),
#   so an RDS failover or a point-in-time restore is no longer per service;
# - the system node group on burstable t4g.medium;
# - Valkey on cache.t4g.micro (still a primary and a replica).
databases = {
  shared = { db_name = "freightflow", instance_class = "db.t4g.small", storage_gb = 20, max_storage_gb = 100 }
}
rds_multi_az         = false
system_instance_type = "t4g.medium"
valkey_node_type     = "cache.t4g.micro"
