terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.26.0"
    }
  }
}

variable "environment" { type = string }
variable "region" { type = string }
variable "cluster_role" { type = string }
variable "vpc_cidr" { type = string }
variable "remote_vpc_cidr" { type = string }
variable "availability_zones" { type = list(string) }
variable "workload_az_count" { type = number }
variable "kubernetes_version" { type = string }
variable "admin_cidrs" { type = list(string) }
variable "node_instance_type" { type = string }
variable "nodes_per_az" { type = number }
variable "redis_node_type" { type = string }
variable "redis_auth_token" {
  type      = string
  sensitive = true
}
variable "postgres_instance_type" { type = string }
variable "postgres_ami_parameter" { type = string }
variable "postgres_secret_name" { type = string }
variable "postgres_dev_data_gib" { type = number }
variable "local_postgres_peers" {
  type = list(object({ name = string, ip = string, region = string }))
}
variable "postgres_peers" {
  type = list(object({ name = string, ip = string, region = string }))
}
variable "backup_repositories" {
  type = list(object({ bucket = string, region = string }))
}
variable "backup_bucket_name" { type = string }
variable "tags" { type = map(string) }

locals {
  name = "youtube-likes-${var.environment}-${var.region}"
  # EKS requires control-plane subnets in at least two AZs. Only AZ a hosts
  # dev worker nodes, PostgreSQL and Redis; prod uses all three AZs.
  network_azs  = { for index, az in slice(var.availability_zones, 0, max(2, var.workload_az_count)) : az => index }
  workload_azs = { for index, az in slice(var.availability_zones, 0, var.workload_az_count) : az => index }
  peers        = { for index, peer in var.local_postgres_peers : peer.name => merge(peer, { index = index }) }
  prod         = var.environment == "prod"
  peer_cidrs   = [for peer in var.postgres_peers : "${peer.ip}/32"]
}

data "aws_partition" "current" {}
