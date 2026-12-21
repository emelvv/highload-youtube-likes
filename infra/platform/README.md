# Cluster platform

This root is applied **after** `infra/terraform/`. It reads the already-created
EKS cluster endpoint and certificate authority through `aws_eks_cluster`; both
Helm and Kubernetes providers authenticate with AWS CLI `eks get-token`.
No kubeconfig, bearer token, private key or AWS credential is checked in.
The runner needs IAM access to describe the clusters, EKS access-entry/RBAC
permissions to install the releases, and network access to the EKS API endpoints.

The same `modules/cluster-platform` module installs primary and, for prod, warm
DR. The aliases `aws.dr`, `helm.dr` and `kubernetes.dr` target `eu-west-1`.
Both prod clusters deliberately belong to **one prod platform state**; dev has
its own platform state. Neither state is shared with the cloud infrastructure
root. The two module calls use the same release catalogue and environment values.

## Files and local checks

`releases.json` contains the exact release names, official repositories, chart
versions, namespaces and values-file selection. Both the module inputs in
`main.tf` and `scripts/check-platform-helm.sh` consume it. Monitoring selects the
explicit `monitoring_values_file` in `envs/dev.tfvars` or `envs/prod.tfvars`.

From the project root, without AWS credentials and without a cluster:

```bash
tofu -chdir=infra/platform init -backend=false
tofu -chdir=infra/platform validate
./scripts/check-platform-helm.sh
```

Use the checked Python environment via `PYTHON_BIN` when PyYAML is not installed
in the default interpreter; `HELM_BIN` and `KUBECONFORM_BIN` can select local tools.
The Helm check downloads pinned chart archives, renders both environments and
checks the four required monitoring CRDs, the Operator Deployment, Prometheus CR,
NodePort/selector agreement, native-sidecar setting and Metrics Server TLS.
Built-in Kubernetes objects are schema-validated with kubeconform against 1.34.0.
The standard kubeconform catalog has no CustomResourceDefinition schema, so CRD
definitions are checked separately for names, scope, storage/served versions and
the presence of an OpenAPI object schema. Monitoring custom resources receive
structural assertions; this check does not
claim full CRD/CEL admission validation or a live Operator reconciliation.

## State and installation prerequisites

`envs/*.backend.hcl` use S3 native lock files (`use_lockfile=true`, Terraform
1.10+ or OpenTofu 1.11.5). The placeholder bucket must first be replaced with a
globally unique, existing **private, encrypted, versioned** state bucket.
Backend permissions must include locking-object create/read/delete in addition
to state-object access. The platform keys are `youtube-likes/dev/platform.tfstate`
and `youtube-likes/prod/platform.tfstate`; cloud state uses different keys.
The coursework checks deliberately use `init -backend=false`, never remote state.

Before a real installation select **one** environment and initialize its backend:

```bash
tofu -chdir=infra/platform init -reconfigure -backend-config=envs/dev.backend.hcl
# or envs/prod.backend.hcl, never both in the same initialized working directory
```

Cloud infrastructure must already contain the EKS clusters, managed worker nodes,
IAM authorization and EBS CSI add-on. This root creates a `gp3` StorageClass using
`ebs.csi.aws.com`, encrypted volumes, expansion and `WaitForFirstConsumer`.
`Retain` avoids deleting monitoring volumes merely by uninstalling a release.
For an existing cluster, import an existing `gp3` StorageClass/namespaces into this
state instead of making two tools own the same objects.

The module owns namespaces `istio-system`, `istio-ingress`, `monitoring`, `likes`.
Injection is enabled in `likes` and `istio-ingress` (the gateway uses its special
`gateway` injection template, not an additional application sidecar). Kubernetes 1.34 and Istio's native sidecar
support allow application init/start and termination ordering; Istiod also sets
`holdApplicationUntilProxyStarts=true`, 15-second drain and 100m/128Mi proxy
requests. The application chart supplies probes, shutdown and mesh policies.

## Agreed interfaces and resource totals

- The cloud root creates the AWS NLB. Gateway is **NodePort**, not LoadBalancer:
  TLS TCP 443 reaches NodePort 30443; NLB HTTP readiness checks use NodePort 30021,
  target port 15021 and `/healthz/ready`. `externalTrafficPolicy=Cluster` permits
  a healthy worker to route to a ready gateway on another worker. Normal HTTPS
  and lifecycle passthrough use different SNI hosts on the same TCP listener.
- Release, ServiceAccount and Service name are `istio-ingressgateway`, in namespace
  `istio-ingress`; the gateway workload has label `istio=ingressgateway` for the
  application Gateway selector and AuthorizationPolicy identity.
- Istio prod: 3 gateway replicas at 350m/384Mi plus 3 Istiod at 300m/256Mi,
  total **1950m / 1920Mi per cluster**, inside the reserved 2 CPU / 2 GiB.
  Dev: one of each at 250m/256Mi, total **500m / 512Mi**.
- Monitoring prod: 2 Prometheus at 850m/3712Mi, each with a 50m/128Mi config
  reloader, plus Operator 200m/512Mi, total **2000m / 8192Mi per cluster**.
  Each Prometheus replica has a 100Gi gp3 PVC (200Gi per prod cluster).
  Dev: Prometheus 350m/768Mi + reloader 50m/64Mi + Operator 100m/192Mi,
  total **500m / 1024Mi**, one 10Gi PVC. Alertmanager, Grafana, exporters,
  kube-state-metrics, admission patch jobs and CRD upgrade jobs are disabled.
- Metrics Server is an additional HPA dependency: prod 2 replicas, total
  **200m / 400Mi**; dev 1 replica **100m / 200Mi**. Its APIService verifies the
  Helm-generated serving certificate with a populated CA bundle. Kubelet TLS
  verification remains enabled and uses the service-account CA, so nodes must
  present trusted serving certificates with InternalIP/Hostname SANs. There is
  no `--kubelet-insecure-tls`. Check APIService and kubelet certificate trust before
  enabling HPA; do not install a second Metrics Server add-on alongside this release.
- Prometheus selects PodMonitor and PrometheusRule objects with `release=monitoring`
  in `monitoring`. The two [PodMonitors](../../monitoring/scrape/pods.yaml) scrape
  ingress Envoy on 15090 and merged application + sidecar metrics on 15020.
  There is no parallel annotation job. Both intervals are 15 s. Retention is
  35 days in prod and 3 days in dev. The existing external Alertmanager is
  reached via Service `monitoring/alertmanager`, port `web`, API v2.
  See [HW4](../../docs/4-operations.md) for sizing and strict verification.

Prometheus replicas use different nodes/zones. EBS PVCs are zonal: after a zone
loss the other replica keeps collecting; automatic cross-zone movement of the
lost EBS volume is not claimed. Istiod/gateway have zone spread with taint-aware
domain calculation. Native-sidecar injection, live routing, IAM, CSI provisioning,
HPA data and SLO performance require later integration tests; local render/validate
do not establish those runtime guarantees. Rotate the Metrics Server serving
certificate before its configured 365-day lifetime expires.

## Pin sources

- [Current official chart repository](https://blob.istio.io/istio-release/charts)
  replaces the retired Google-hosted repository; see the
  [official migration notice](https://istio.io/latest/blog/2026/retirement-of-gcp/).
- [Istio 1.32.1 official release](https://github.com/istio/istio/releases/tag/1.32.1)
  and [supported Kubernetes versions](https://istio.io/latest/docs/releases/supported-releases/).
- [kube-prometheus-stack 96.2.1 chart](https://github.com/prometheus-community/helm-charts/blob/kube-prometheus-stack-96.2.1/charts/kube-prometheus-stack/Chart.yaml).
- [Metrics Server chart 3.13.1](https://github.com/kubernetes-sigs/metrics-server/releases/tag/metrics-server-helm-chart-3.13.1).
- [Helm provider 3.3.0](https://github.com/hashicorp/terraform-provider-helm/releases/tag/v3.3.0),
  [Kubernetes provider 2.38.0](https://github.com/hashicorp/terraform-provider-kubernetes/releases/tag/v2.38.0),
  [AWS provider 6.26.0](https://github.com/hashicorp/terraform-provider-aws/releases/tag/v6.26.0).
