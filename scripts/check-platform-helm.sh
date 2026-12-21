#!/usr/bin/env bash
set -euo pipefail
PROJECT_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export PROJECT_ROOT
exec "${PYTHON_BIN:-python3}" - <<'PY'
"""Render the exact releases/values consumed by infra/platform/main.tf; no cluster."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import sys

try:
    import yaml
except ImportError:
    raise SystemExit("PyYAML is required; set PYTHON_BIN to the checking environment.")

# Kubernetes YAML permits the standalone '=' string in CRD enum values.
# PyYAML's legacy YAML 1.1 resolver tags it as the unsupported special 'value'
# node; remove only that resolver rather than changing the published chart.
class KubernetesLoader(yaml.SafeLoader):
    yaml_implicit_resolvers = {
        key: [(tag, pattern) for tag, pattern in entries if tag != "tag:yaml.org,2002:value"]
        for key, entries in yaml.SafeLoader.yaml_implicit_resolvers.items()
    }

root = Path(os.environ["PROJECT_ROOT"])
platform = root / "infra/platform"
out = Path(os.environ.get("PLATFORM_RENDER_DIR", root.parent / "verification/platform"))
cache = out / "charts"
cache.mkdir(parents=True, exist_ok=True)
catalog = json.loads((platform / "releases.json").read_text())
helm = os.environ.get("HELM_BIN", "helm")
kubeconform = os.environ.get("KUBECONFORM_BIN", "kubeconform")

def read_yaml(path):
    return yaml.load(path.read_text(), Loader=KubernetesLoader)

def cpu(value):
    text = str(value)
    return float(text[:-1]) if text.endswith("m") else float(text) * 1000

def memory(value):
    text = str(value)
    for suffix, multiplier in (("Gi", 1024), ("Mi", 1), ("Ki", 1/1024)):
        if text.endswith(suffix):
            return float(text[:-len(suffix)]) * multiplier
    raise ValueError(f"Unsupported memory quantity {value}")

def requests(resources):
    values = resources["requests"]
    return cpu(values["cpu"]), memory(values["memory"])

def values_for(release_key, release, environment):
    names = release["values"][environment]
    if release_key == "monitoring":
        # This variable, not a second copy of Helm values in this script, selects the file.
        tfvars = (platform / "envs" / f"{environment}.tfvars").read_text()
        names = [re.search(r'^monitoring_values_file\s*=\s*"([^"]+)"', tfvars, re.M)[1]]
    return [platform / name for name in names]

summary = {"kubernetes_version": catalog["kubernetes_version"], "environments": {}}
for environment in ("dev", "prod"):
    env_out = out / environment
    env_out.mkdir(parents=True, exist_ok=True)
    rendered = {}
    selected = {}
    for key, release in catalog["releases"].items():
        chart_file = cache / f'{release["chart"]}-{release["version"]}.tgz'
        if not chart_file.exists():
            subprocess.run([helm, "pull", release["chart"], "--repo", release["repository"],
                            "--version", release["version"], "--destination", str(cache)], check=True)
        with tarfile.open(chart_file) as chart:
            member = chart.extractfile(f'{release["chart"]}/Chart.yaml')
            metadata = yaml.load(member.read(), Loader=KubernetesLoader)
            assert str(metadata["version"]) == release["version"], (key, metadata)
        files = values_for(key, release, environment)
        selected[key] = read_yaml(files[-1])
        flags = ["--namespace", release["namespace"], "--kube-version", catalog["kubernetes_version"]]
        for file in files:
            flags += ["-f", str(file)]
        subprocess.run([helm, "lint", str(chart_file), *flags], check=True)
        command = [helm, "template", release["name"], str(chart_file), "--include-crds", *flags]
        document = subprocess.check_output(command, text=True)
        (env_out / f"{key}.yaml").write_text(document)
        rendered[key] = [item for item in yaml.load_all(document, Loader=KubernetesLoader) if item]
        print(f'{environment}: rendered {release["name"]} {release["version"]}', flush=True)

    monitoring = rendered["monitoring"]
    crds = {x["metadata"]["name"] for x in monitoring if x["kind"] == "CustomResourceDefinition"}
    required = {"prometheuses.monitoring.coreos.com", "servicemonitors.monitoring.coreos.com",
                "podmonitors.monitoring.coreos.com", "prometheusrules.monitoring.coreos.com"}
    assert required <= crds, required - crds
    prometheus = [x for x in monitoring if x["kind"] == "Prometheus"]
    assert len(prometheus) == 1, "One Prometheus CR (with configured replicas) is required"
    operator = [x for x in monitoring if x["kind"] == "Deployment" and "operator" in x["metadata"]["name"]]
    assert len(operator) == 1, "Prometheus Operator Deployment is required"
    mon_values = selected["monitoring"]
    operator_container = operator[0]["spec"]["template"]["spec"]["containers"][0]
    assert operator_container["resources"] == mon_values["prometheusOperator"]["resources"]
    for key in ("grafana", "alertmanager", "nodeExporter", "kubeStateMetrics"):
        assert mon_values[key]["enabled"] is False, key
    spec = prometheus[0]["spec"]
    configured_spec = mon_values["prometheus"]["prometheusSpec"]
    assert spec["replicas"] == configured_spec["replicas"]
    assert spec["resources"] == configured_spec["resources"]
    assert spec["storage"]["volumeClaimTemplate"]["spec"]["resources"]["requests"]["storage"] == configured_spec["storageSpec"]["volumeClaimTemplate"]["spec"]["resources"]["requests"]["storage"]
    prom_cpu, prom_memory = requests(configured_spec["resources"])
    reload_cpu, reload_memory = requests(mon_values["prometheusOperator"]["prometheusConfigReloader"]["resources"])
    op_cpu, op_memory = requests(mon_values["prometheusOperator"]["resources"])
    replicas = int(spec["replicas"])
    monitoring_budget = {"cpu_m": op_cpu + replicas * (prom_cpu + reload_cpu),
                         "memory_Mi": op_memory + replicas * (prom_memory + reload_memory)}

    gateway = [x for x in rendered["gateway"] if x["kind"] == "Service"][0]
    assert gateway["spec"]["type"] == selected["gateway"]["service"]["type"] == "NodePort"
    assert gateway["spec"]["externalTrafficPolicy"] == "Cluster"
    assert gateway["spec"]["ports"] == selected["gateway"]["service"]["ports"]
    assert gateway["spec"]["selector"]["istio"] == "ingressgateway"
    gateway_deployment = [x for x in rendered["gateway"] if x["kind"] == "Deployment"][0]
    assert gateway_deployment["spec"]["template"]["spec"]["serviceAccountName"] == "istio-ingressgateway"
    istiod = [x for x in rendered["istiod"] if x["kind"] == "Deployment"][0]
    env = {x["name"]: x.get("value") for x in istiod["spec"]["template"]["spec"]["containers"][0]["env"]}
    assert env.get("ENABLE_NATIVE_SIDECARS") == "true"
    metric_api = [x for x in rendered["metrics_server"] if x["kind"] == "APIService"][0]
    assert not metric_api["spec"].get("insecureSkipTLSVerify", False)
    assert metric_api["spec"].get("caBundle"), "A serving certificate CA must be pinned in APIService"
    metric_deployment = [x for x in rendered["metrics_server"] if x["kind"] == "Deployment"][0]
    assert all("--kubelet-insecure-tls" not in arg for arg in metric_deployment["spec"]["template"]["spec"]["containers"][0]["args"])

    # HW4 also checks the entire unmodified stream in check_operations.py.
    # Validate available built-in schemas. The default kubeconform catalog has no
    # CustomResourceDefinition schema; check CRD definition structure explicitly.
    # Prometheus CRs are checked above, not claimed as full CRD/CEL validation.
    core_groups = {"v1", "apps/v1", "autoscaling/v2", "policy/v1", "rbac.authorization.k8s.io/v1",
                   "admissionregistration.k8s.io/v1", "apiregistration.k8s.io/v1",
                   "networking.k8s.io/v1", "batch/v1"}
    all_objects = [x for objects in rendered.values() for x in objects]
    for crd in [x for x in all_objects if x["kind"] == "CustomResourceDefinition"]:
        definition = crd["spec"]
        assert crd["apiVersion"] == "apiextensions.k8s.io/v1"
        assert crd["metadata"]["name"] == definition["names"]["plural"] + "." + definition["group"]
        assert definition["scope"] in ("Namespaced", "Cluster")
        assert sum(bool(v["storage"]) for v in definition["versions"]) == 1
        assert any(v["served"] for v in definition["versions"])
        assert all(v["schema"]["openAPIV3Schema"]["type"] == "object" for v in definition["versions"])
    builtins = [x for x in all_objects if x["apiVersion"] in core_groups]
    schema_input = yaml.safe_dump_all(builtins, sort_keys=False)
    subprocess.run([kubeconform, "-strict", "-summary", "-kubernetes-version", catalog["kubernetes_version"]],
                   input=schema_input, text=True, check=True)
    custom_kinds = sorted({f'{x["apiVersion"]}/{x["kind"]}' for x in all_objects if x["apiVersion"] not in core_groups})
    summary["environments"][environment] = {"monitoring_requests": monitoring_budget,
        "builtin_objects_schema_validated": len(builtins), "custom_kinds_structurally_checked": custom_kinds,
        "required_prometheus_crds_present": sorted(required)}

(out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
print(json.dumps(summary, indent=2))
PY
