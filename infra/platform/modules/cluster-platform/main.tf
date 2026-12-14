resource "kubernetes_namespace_v1" "platform" {
  for_each = toset(["istio-system", "istio-ingress", "monitoring", "likes"])
  metadata {
    name = each.value
    labels = {
      "istio-injection"   = contains(["likes", "istio-ingress"], each.value) ? "enabled" : "disabled"
      "likes.environment" = var.environment
    }
  }
}

resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name = "gp3"
  }
  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Retain"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = {
    type      = "gp3"
    encrypted = "true"
    fsType    = "ext4"
  }
}

resource "helm_release" "istio_base" {
  name             = var.releases.istio_base.name
  repository       = var.releases.istio_base.repository
  chart            = var.releases.istio_base.chart
  version          = var.releases.istio_base.version
  namespace        = var.releases.istio_base.namespace
  create_namespace = true
  values           = var.release_values.istio_base
  atomic           = true
  wait             = true
  timeout          = 600
  depends_on       = [kubernetes_namespace_v1.platform]
}

resource "helm_release" "istiod" {
  name             = var.releases.istiod.name
  repository       = var.releases.istiod.repository
  chart            = var.releases.istiod.chart
  version          = var.releases.istiod.version
  namespace        = var.releases.istiod.namespace
  create_namespace = true
  values           = var.release_values.istiod
  atomic           = true
  wait             = true
  timeout          = 600
  depends_on       = [helm_release.istio_base]
}

resource "helm_release" "gateway" {
  name             = var.releases.gateway.name
  repository       = var.releases.gateway.repository
  chart            = var.releases.gateway.chart
  version          = var.releases.gateway.version
  namespace        = var.releases.gateway.namespace
  create_namespace = true
  values           = var.release_values.gateway
  atomic           = true
  wait             = true
  timeout          = 600
  depends_on       = [helm_release.istiod]
}

resource "helm_release" "monitoring" {
  name             = var.releases.monitoring.name
  repository       = var.releases.monitoring.repository
  chart            = var.releases.monitoring.chart
  version          = var.releases.monitoring.version
  namespace        = var.releases.monitoring.namespace
  create_namespace = true
  values           = var.release_values.monitoring
  skip_crds        = false
  atomic           = true
  wait             = true
  timeout          = 900
  depends_on       = [kubernetes_namespace_v1.platform, kubernetes_storage_class_v1.gp3]
}

resource "helm_release" "metrics_server" {
  name             = var.releases.metrics_server.name
  repository       = var.releases.metrics_server.repository
  chart            = var.releases.metrics_server.chart
  version          = var.releases.metrics_server.version
  namespace        = var.releases.metrics_server.namespace
  create_namespace = true
  values           = var.release_values.metrics_server
  atomic           = true
  wait             = true
  timeout          = 600
}
