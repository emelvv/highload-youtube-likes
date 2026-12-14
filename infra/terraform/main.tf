data "aws_caller_identity" "current" {}

locals {
  prod = var.environment == "prod"
  tags = {
    Project     = "youtube-likes"
    Environment = var.environment
    ManagedBy   = "terraform"
    Assignment  = "highload-hw3"
  }
  primary_cidr = local.prod ? "10.60.0.0/16" : "10.50.0.0/16"
  dr_cidr      = "10.70.0.0/16"
  primary_azs  = ["eu-central-1a", "eu-central-1b", "eu-central-1c"]
  dr_azs       = ["eu-west-1a", "eu-west-1b", "eu-west-1c"]
  primary_peers = [for index in range(local.prod ? 3 : 1) : {
    name   = local.prod ? "pg_fra_${["a", "b", "c"][index]}" : "pg_dev_a"
    ip     = cidrhost(cidrsubnet(local.primary_cidr, 8, 20 + index), 20)
    region = "eu-central-1"
  }]
  dr_peers = local.prod ? [for index in range(3) : {
    name   = "pg_dub_${["a", "b", "c"][index]}"
    ip     = cidrhost(cidrsubnet(local.dr_cidr, 8, 20 + index), 20)
    region = "eu-west-1"
  }] : []
  postgres_peers = concat(local.primary_peers, local.dr_peers)
  backup_repositories = concat([{
    bucket = "youtube-likes-${var.environment}-${data.aws_caller_identity.current.account_id}-eu-central-1-backups"
    region = "eu-central-1"
    }], local.prod ? [{
    bucket = "youtube-likes-${var.environment}-${data.aws_caller_identity.current.account_id}-eu-west-1-backups"
    region = "eu-west-1"
  }] : [])
}

module "primary" {
  source = "./modules/region"

  environment            = var.environment
  region                 = "eu-central-1"
  cluster_role           = "primary"
  vpc_cidr               = local.primary_cidr
  remote_vpc_cidr        = local.prod ? local.dr_cidr : null
  availability_zones     = local.primary_azs
  workload_az_count      = local.prod ? 3 : 1
  kubernetes_version     = var.kubernetes_version
  admin_cidrs            = var.admin_cidrs
  node_instance_type     = var.node_instance_type
  nodes_per_az           = var.nodes_per_az
  redis_node_type        = var.redis_node_type
  redis_auth_token       = var.redis_auth_token
  postgres_instance_type = var.postgres_instance_type
  postgres_ami_parameter = var.postgres_ami_parameter
  postgres_secret_name   = var.postgres_secret_name
  postgres_dev_data_gib  = var.postgres_dev_data_gib
  local_postgres_peers   = local.primary_peers
  postgres_peers         = local.postgres_peers
  backup_repositories    = local.backup_repositories
  backup_bucket_name     = local.backup_repositories[0].bucket
  tags                   = local.tags
}

module "dr" {
  count  = local.prod ? 1 : 0
  source = "./modules/region"
  providers = {
    aws = aws.dr
  }

  environment            = var.environment
  region                 = "eu-west-1"
  cluster_role           = "standby-region"
  vpc_cidr               = local.dr_cidr
  remote_vpc_cidr        = local.primary_cidr
  availability_zones     = local.dr_azs
  workload_az_count      = 3
  kubernetes_version     = var.kubernetes_version
  admin_cidrs            = var.admin_cidrs
  node_instance_type     = var.node_instance_type
  nodes_per_az           = var.nodes_per_az
  redis_node_type        = var.redis_node_type
  redis_auth_token       = var.redis_auth_token
  postgres_instance_type = var.postgres_instance_type
  postgres_ami_parameter = var.postgres_ami_parameter
  postgres_secret_name   = var.postgres_secret_name
  postgres_dev_data_gib  = var.postgres_dev_data_gib
  local_postgres_peers   = local.dr_peers
  postgres_peers         = local.postgres_peers
  backup_repositories    = local.backup_repositories
  backup_bucket_name     = local.backup_repositories[1].bucket
  tags                   = local.tags
}

resource "aws_vpc_peering_connection" "regions" {
  count = local.prod ? 1 : 0

  vpc_id      = module.primary.vpc_id
  peer_vpc_id = module.dr[0].vpc_id
  peer_region = "eu-west-1"
  auto_accept = false
  tags        = merge(local.tags, { Name = "youtube-likes-prod-regional-replication" })
}

resource "aws_vpc_peering_connection_accepter" "dr" {
  count    = local.prod ? 1 : 0
  provider = aws.dr

  vpc_peering_connection_id = aws_vpc_peering_connection.regions[0].id
  auto_accept               = true
}

resource "aws_route" "primary_to_dr" {
  for_each = local.prod ? module.primary.private_route_tables : {}

  route_table_id            = each.value
  destination_cidr_block    = local.dr_cidr
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.dr[0].id
}

resource "aws_route" "dr_to_primary" {
  for_each = local.prod ? module.dr[0].private_route_tables : {}
  provider = aws.dr

  route_table_id            = each.value
  destination_cidr_block    = local.primary_cidr
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.dr[0].id
}
