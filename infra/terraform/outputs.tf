output "clusters" {
  description = "Non-secret connection metadata for the separately managed platform state."
  value = merge({ "eu-central-1" = module.primary.cluster }, local.prod ? {
    "eu-west-1" = module.dr[0].cluster
  } : {})
}

output "ingress" {
  description = "NLBs pass TCP/443 to Istio NodePort 30443; certificates are managed in the platform, not on the NLB."
  value = merge({ "eu-central-1" = module.primary.ingress }, local.prod ? {
    "eu-west-1" = module.dr[0].ingress
  } : {})
}

output "redis_endpoints" {
  description = "Use rediss/TLS and the external AUTH token. Caches are independently rebuilt in each region."
  value = merge({ "eu-central-1" = module.primary.redis_endpoint }, local.prod ? {
    "eu-west-1" = module.dr[0].redis_endpoint
  } : {})
}

output "postgres_nodes" {
  value       = local.postgres_peers
  description = "Private addresses only. Connect through the primary-aware application/Patroni configuration with verified TLS; this is not a public database endpoint."
}

output "backup_repositories" {
  value = local.backup_repositories
}
