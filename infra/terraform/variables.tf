variable "environment" {
  type        = string
  description = "The same modules implement the isolated dev and prod environments."
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be dev or prod."
  }
}

variable "kubernetes_version" {
  type        = string
  default     = "1.34"
  description = "Pinned to the Kubernetes schema used by the local checks."
  validation {
    condition     = var.kubernetes_version == "1.34"
    error_message = "This submission is sized and checked for EKS 1.34."
  }
}

variable "admin_cidrs" {
  type        = list(string)
  description = "Trusted operator egress addresses for the public EKS API. No SSH or database exposure. Replace the documentation subnet before deployment."
  validation {
    condition     = length(var.admin_cidrs) > 0 && alltrue([for cidr in var.admin_cidrs : can(cidrnetmask(cidr)) && cidr != "0.0.0.0/0"])
    error_message = "Use explicit trusted IPv4 CIDRs; the public EKS API must not be open to the Internet."
  }
}

variable "redis_auth_token" {
  type        = string
  sensitive   = true
  default     = null
  description = "Supply from an external secret store through TF_VAR_redis_auth_token. Never commit tokens; encrypted remote state still contains this sensitive resource input."
  validation {
    condition     = var.redis_auth_token == null ? true : can(regex("^[a-zA-Z0-9!&#$^<>-]{16,128}$", var.redis_auth_token))
    error_message = "The ElastiCache AUTH token must contain 16-128 supported characters."
  }
}

variable "postgres_ami_parameter" {
  type        = string
  description = "Name of an existing regional SSM parameter containing the baked Ubuntu 24.04 PostgreSQL AMI ID."
}

variable "postgres_secret_name" {
  type        = string
  description = "Existing regional Secrets Manager secret: database credentials and mTLS material. Terraform reads only secret metadata, not its value."
}

variable "node_instance_type" {
  type = string
}

variable "nodes_per_az" {
  type = number
  validation {
    condition     = var.nodes_per_az >= 1 && floor(var.nodes_per_az) == var.nodes_per_az
    error_message = "nodes_per_az must be a positive whole number."
  }
}

variable "redis_node_type" {
  type = string
}

variable "postgres_instance_type" {
  type = string
}

variable "postgres_dev_data_gib" {
  type        = number
  default     = 100
  description = "Dedicated gp3 data volume in dev; production uses eight instance-store NVMe devices."
}
