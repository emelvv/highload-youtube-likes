variable "environment" {
  type        = string
  description = "The same module and chart values structure serve dev and prod."
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be dev or prod."
  }
}

variable "primary_region" {
  type        = string
  description = "AWS region of the primary EKS cluster."
}

variable "cluster_name" {
  type        = string
  description = "Name created by infra/terraform; endpoint/CA are read from EKS, not pasted."
}

variable "enable_dr" {
  type        = bool
  default     = false
  description = "Install the same releases in the warm DR cluster, in the same prod platform state."
}

variable "dr_region" {
  type    = string
  default = "eu-west-1"
}

variable "dr_cluster_name" {
  type    = string
  default = "youtube-likes-prod-eu-west-1"
}

variable "monitoring_values_file" {
  type        = string
  description = "Monitoring values file relative to infra/platform, selected in envs/*.tfvars."
  validation {
    condition     = contains(["monitoring-values-dev.yaml", "monitoring-values-prod.yaml"], var.monitoring_values_file)
    error_message = "Select a checked-in monitoring values file."
  }
}
