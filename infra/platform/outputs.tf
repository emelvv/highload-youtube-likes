output "clusters" {
  value = concat([var.cluster_name], var.enable_dr ? [var.dr_cluster_name] : [])
}

output "releases" {
  value       = { for key, item in local.catalog.releases : key => "${item.name}:${item.version}" }
  description = "The same releases and environment values are installed in primary and optional DR."
}
