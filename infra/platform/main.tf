locals {
  # This is also the source of truth consumed by scripts/check-platform-helm.sh.
  catalog = jsondecode(file("${path.module}/releases.json"))
  release_values = {
    for key, release in local.catalog.releases : key => [
      for filename in(key == "monitoring" ? [var.monitoring_values_file] : release.values[var.environment]) :
      file("${path.module}/${filename}")
    ]
  }
}

module "primary" {
  source = "./modules/cluster-platform"
  providers = {
    helm       = helm
    kubernetes = kubernetes
  }
  environment    = var.environment
  releases       = local.catalog.releases
  release_values = local.release_values
}

module "dr" {
  count  = var.enable_dr ? 1 : 0
  source = "./modules/cluster-platform"
  providers = {
    helm       = helm.dr
    kubernetes = kubernetes.dr
  }
  environment    = var.environment
  releases       = local.catalog.releases
  release_values = local.release_values
}

check "matching_environment_values" {
  assert {
    condition     = var.monitoring_values_file == "monitoring-values-${var.environment}.yaml"
    error_message = "The monitoring file must match environment."
  }
}

check "dr_is_prod" {
  assert {
    condition     = !var.enable_dr || var.environment == "prod"
    error_message = "The additional warm DR cluster is part of prod, not dev."
  }
}
