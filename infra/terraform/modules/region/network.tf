resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = merge(var.tags, { Name = local.name })
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
}

resource "aws_subnet" "public" {
  for_each = local.network_azs

  vpc_id                  = aws_vpc.this.id
  availability_zone       = each.key
  cidr_block              = cidrsubnet(var.vpc_cidr, 8, each.value)
  map_public_ip_on_launch = false
  tags = merge(var.tags, {
    Name                     = "${local.name}-public-${each.key}"
    "kubernetes.io/role/elb" = "1"
  })
}

resource "aws_subnet" "private" {
  for_each = local.network_azs

  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 10 + each.value)
  tags = merge(var.tags, {
    Name                              = "${local.name}-eks-${each.key}"
    "kubernetes.io/role/internal-elb" = "1"
  })
}

resource "aws_subnet" "data" {
  for_each = local.workload_azs

  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 20 + each.value)
  tags              = merge(var.tags, { Name = "${local.name}-data-${each.key}" })
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
}

resource "aws_route" "internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_route_table_association" "public" {
  for_each       = aws_subnet.public
  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  for_each = local.workload_azs
  domain   = "vpc"
}

resource "aws_nat_gateway" "this" {
  for_each = local.workload_azs

  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id
  depends_on    = [aws_internet_gateway.this]
}

resource "aws_route_table" "private" {
  for_each = local.network_azs
  vpc_id   = aws_vpc.this.id
  tags     = merge(var.tags, { Name = "${local.name}-private-${each.key}" })
}

resource "aws_route" "nat" {
  for_each = local.network_azs

  route_table_id         = aws_route_table.private[each.key].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.this[var.availability_zones[local.prod ? each.value : 0]].id
}

resource "aws_route_table_association" "private" {
  for_each       = aws_subnet.private
  subnet_id      = each.value.id
  route_table_id = aws_route_table.private[each.key].id
}

resource "aws_route_table_association" "data" {
  for_each       = aws_subnet.data
  subnet_id      = each.value.id
  route_table_id = aws_route_table.private[each.key].id
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [for route_table in aws_route_table.private : route_table.id]
}

resource "aws_security_group" "nodes" {
  name_prefix = "${local.name}-nodes-"
  description = "EKS worker access to private services and NLB NodePorts; no SSH."
  vpc_id      = aws_vpc.this.id
  egress {
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "nlb" {
  name_prefix = "${local.name}-nlb-"
  description = "Public TCP TLS passthrough to Istio; no plaintext public listener."
  vpc_id      = aws_vpc.this.id
  ingress {
    protocol    = "tcp"
    from_port   = 443
    to_port     = 443
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    protocol        = "tcp"
    from_port       = 30021
    to_port         = 30443
    security_groups = [aws_security_group.nodes.id]
  }
}

resource "aws_security_group_rule" "ingress_nodeport" {
  for_each = { tls = 30443, readiness = 30021 }

  type                     = "ingress"
  security_group_id        = aws_security_group.nodes.id
  source_security_group_id = aws_security_group.nlb.id
  protocol                 = "tcp"
  from_port                = each.value
  to_port                  = each.value
}

resource "aws_security_group" "postgres" {
  name_prefix = "${local.name}-postgres-"
  description = "Private PostgreSQL TLS, Patroni mTLS and etcd TLS only."
  vpc_id      = aws_vpc.this.id
  egress {
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group_rule" "postgres_apps" {
  type                     = "ingress"
  security_group_id        = aws_security_group.postgres.id
  source_security_group_id = aws_security_group.nodes.id
  protocol                 = "tcp"
  from_port                = 5432
  to_port                  = 5432
  description              = "TLS SQL connections from local EKS nodes and VPC-CNI pods."
}

resource "aws_security_group_rule" "postgres_remote_apps" {
  count = var.remote_vpc_cidr == null ? 0 : 1

  type              = "ingress"
  security_group_id = aws_security_group.postgres.id
  cidr_blocks       = [for index in range(3) : cidrsubnet(var.remote_vpc_cidr, 8, 10 + index)]
  protocol          = "tcp"
  from_port         = 5432
  to_port           = 5432
  description       = "TLS SQL from the other region through private peering, never public Internet."
}

resource "aws_security_group_rule" "postgres_peers" {
  for_each = { postgres = 5432, patroni = 8008, etcd_client = 2379, etcd_peer = 2380 }

  type              = "ingress"
  security_group_id = aws_security_group.postgres.id
  cidr_blocks       = local.peer_cidrs
  protocol          = "tcp"
  from_port         = each.value
  to_port           = each.value
}

resource "aws_security_group" "redis" {
  name_prefix = "${local.name}-redis-"
  description = "Only local EKS workloads can access Redis over TLS with AUTH."
  vpc_id      = aws_vpc.this.id
  ingress {
    protocol        = "tcp"
    from_port       = 6379
    to_port         = 6379
    security_groups = [aws_security_group.nodes.id]
  }
  egress {
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = [var.vpc_cidr]
  }
}
