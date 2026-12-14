resource "aws_elasticache_subnet_group" "this" {
  name       = "${local.name}-redis"
  subnet_ids = [for subnet in aws_subnet.data : subnet.id]
}

resource "aws_elasticache_parameter_group" "this" {
  name   = "${local.name}-redis7"
  family = "redis7"

  parameter {
    name  = "maxmemory-policy"
    value = "allkeys-lru"
  }
}

resource "aws_elasticache_replication_group" "this" {
  replication_group_id        = "yl-${var.environment}-${var.region}"
  description                 = "Disposable per-region public counter cache, rebuilt from PostgreSQL"
  engine                      = "redis"
  engine_version              = "7.1"
  node_type                   = var.redis_node_type
  port                        = 6379
  num_cache_clusters          = local.prod ? 3 : 1
  preferred_cache_cluster_azs = slice(var.availability_zones, 0, var.workload_az_count)
  multi_az_enabled            = local.prod
  automatic_failover_enabled  = local.prod
  subnet_group_name           = aws_elasticache_subnet_group.this.name
  security_group_ids          = [aws_security_group.redis.id]
  parameter_group_name        = aws_elasticache_parameter_group.this.name
  at_rest_encryption_enabled  = true
  transit_encryption_enabled  = true
  transit_encryption_mode     = "required"
  auth_token                  = var.redis_auth_token
  auth_token_update_strategy  = "SET"
  snapshot_retention_limit    = 0
  auto_minor_version_upgrade  = false
  apply_immediately           = false

  lifecycle {
    precondition {
      condition     = var.redis_auth_token != null
      error_message = "Before an authorized plan/apply, supply redis_auth_token securely from an external secret store."
    }
  }
}
