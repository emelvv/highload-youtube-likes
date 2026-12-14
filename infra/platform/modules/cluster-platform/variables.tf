terraform {
  required_providers {
    helm = {
      source = "hashicorp/helm"
    }
    kubernetes = {
      source = "hashicorp/kubernetes"
    }
  }
}

variable "environment" {
  type = string
}

variable "releases" {
  type = map(object({
    name       = string
    repository = string
    chart      = string
    version    = string
    namespace  = string
    values     = map(list(string))
  }))
}

variable "release_values" {
  type = map(list(string))
}
