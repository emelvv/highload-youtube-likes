provider "aws" {
  region = var.primary_region
}

provider "aws" {
  alias  = "dr"
  region = var.dr_region
}

data "aws_eks_cluster" "primary" {
  name = var.cluster_name
}

data "aws_eks_cluster" "dr" {
  count    = var.enable_dr ? 1 : 0
  provider = aws.dr
  name     = var.dr_cluster_name
}

locals {
  # The fallback is only for the unused alias in dev; no DR data call/module is made.
  dr_endpoint = var.enable_dr ? data.aws_eks_cluster.dr[0].endpoint : data.aws_eks_cluster.primary.endpoint
  dr_ca       = var.enable_dr ? data.aws_eks_cluster.dr[0].certificate_authority[0].data : data.aws_eks_cluster.primary.certificate_authority[0].data
}

provider "helm" {
  kubernetes = {
    host                   = data.aws_eks_cluster.primary.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.primary.certificate_authority[0].data)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--region", var.primary_region, "--cluster-name", var.cluster_name]
    }
  }
}

provider "helm" {
  alias = "dr"
  kubernetes = {
    host                   = local.dr_endpoint
    cluster_ca_certificate = base64decode(local.dr_ca)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--region", var.dr_region, "--cluster-name", var.dr_cluster_name]
    }
  }
}

provider "kubernetes" {
  host                   = data.aws_eks_cluster.primary.endpoint
  cluster_ca_certificate = base64decode(data.aws_eks_cluster.primary.certificate_authority[0].data)
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--region", var.primary_region, "--cluster-name", var.cluster_name]
  }
}

provider "kubernetes" {
  alias                  = "dr"
  host                   = local.dr_endpoint
  cluster_ca_certificate = base64decode(local.dr_ca)
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--region", var.dr_region, "--cluster-name", var.dr_cluster_name]
  }
}
