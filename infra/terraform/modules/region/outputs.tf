output "vpc_id" {
  value = aws_vpc.this.id
}

output "private_route_tables" {
  value = { for az, route_table in aws_route_table.private : az => route_table.id }
}

output "cluster" {
  value = {
    name                       = aws_eks_cluster.this.name
    region                     = var.region
    endpoint                   = aws_eks_cluster.this.endpoint
    certificate_authority_data = aws_eks_cluster.this.certificate_authority[0].data
    ebs_csi_role_arn           = aws_iam_role.ebs_csi.arn
  }
}

output "ingress" {
  value = {
    dns_name = aws_lb.ingress.dns_name
    zone_id  = aws_lb.ingress.zone_id
    arn      = aws_lb.ingress.arn
  }
}

output "redis_endpoint" {
  value = {
    host = aws_elasticache_replication_group.this.primary_endpoint_address
    port = aws_elasticache_replication_group.this.port
    tls  = true
  }
}
