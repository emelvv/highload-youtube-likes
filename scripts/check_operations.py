#!/usr/bin/env python3
"""HW4. Validate the manifests that the releases and Argo CD actually deliver."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import yaml


ROOT = Path(__file__).resolve().parents[1]
K8S = json.loads((ROOT / "infra/platform/releases.json").read_text())["kubernetes_version"]
HELM = os.environ.get("HELM_BIN", "helm")
KUBE = os.environ.get("KUBECONFORM_BIN", "kubeconform")
PROM = os.environ.get("PROMTOOL_BIN", "promtool")
GIT = "https://github.com/emelvv/highload-youtube-likes.git"
RAW = "https://raw.githubusercontent.com/"
ARGO = RAW + "argoproj/argo-cd/v3.2.3/manifests/crds/"
API = RAW + f"kubernetes/kubernetes/v{K8S}/api/openapi-spec/v3/"
SOURCES = {
    "application-crd.yaml": (ARGO + "application-crd.yaml",
                             "8f7ab4fc146af169e1033a97ea55ad77687b98d7ba95bf39f286ab751e7504f3"),
    "appproject-crd.yaml": (ARGO + "appproject-crd.yaml",
                            "d3b1e7d1c88146d6476d6458c824fea85aac56c1129f7d9c97acca14d98f76ad"),
    "apiextensions.json": (API + "apis__apiextensions.k8s.io__v1_openapi.json",
                           "e67d9d38b1cd5d7e74181275586105f58c5ac0d364f619dfe1dd2d63f11a2eb4"),
}


class Loader(getattr(yaml, "CSafeLoader", yaml.SafeLoader)):
    # Standalone '=' occurs as a legal enum value in the Istio CRDs.
    yaml_implicit_resolvers = {
        k: [(tag, pat) for tag, pat in rules if tag != "tag:yaml.org,2002:value"]
        for k, rules in yaml.SafeLoader.yaml_implicit_resolvers.items()
    }


def read(*files):
    return [doc for path in files for doc in yaml.load_all(path.read_text(), Loader=Loader) if doc]


def get_sources(path):
    path.mkdir(parents=True, exist_ok=True)
    for name, (url, digest) in SOURCES.items():
        dest = path / name
        if not dest.exists():
            subprocess.run(["curl", "-fsSL", "--retry", "3", url, "-o", str(dest)], check=True)
        if hashlib.sha256(dest.read_bytes()).hexdigest() != digest:
            raise ValueError(f"{name}: unexpected SHA256")


def strict(schema):
    """Close declared structs only. Keep maps and fields preserved by Kubernetes."""
    if not isinstance(schema, dict):
        return
    if schema.get("properties") and not schema.get("x-kubernetes-preserve-unknown-fields"):
        schema.setdefault("additionalProperties", False)
    if schema.get("x-kubernetes-int-or-string") and "anyOf" not in schema:
        schema["type"] = ["integer", "string"]
    if schema.get("nullable") and isinstance(schema.get("type"), str):
        schema["type"] = [schema["type"], "null"]
    for child in schema.get("properties", {}).values():
        strict(child)
    for key in ("additionalProperties", "items"):
        strict(schema.get(key))
    for key in ("allOf", "oneOf", "anyOf"):
        for child in schema.get(key, []):
            strict(child)


def make_schemas(directory, sources, manifests):
    # Kubernetes' built-in schema catalog omits apiextensions/v1 CRD.
    # Preserve the recursive OpenAPI references for the CRD envelopes.
    components = json.loads((sources / "apiextensions.json").read_text())["components"]
    prefix = "io.k8s.apiextensions-apiserver.pkg.apis.apiextensions.v1."
    ref = "#/components/schemas/" + prefix
    types = components["schemas"]
    for name, other in [("Bool", {"type": "boolean"}),
                        ("Array", {"type": "array", "items": {"$ref": ref + "JSONSchemaProps"}}),
                        ("StringArray", {"type": "array", "items": {"type": "string"}})]:
        types[prefix + "JSONSchemaPropsOr" + name]["anyOf"] = [
            {"$ref": ref + "JSONSchemaProps"}, other]
    for schema in types.values():
        strict(schema)

    def save(group, kind, version, data):
        file = directory / group / f"{kind.lower()}_{version}.json"
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(json.dumps(data))

    save("apiextensions.k8s.io", "CustomResourceDefinition", "v1",
         {"$ref": ref + "CustomResourceDefinition", "components": components})
    crds = [item for item in manifests if item["kind"] == "CustomResourceDefinition"]
    crds.extend(read(sources / "application-crd.yaml", sources / "appproject-crd.yaml"))
    for resource in crds:
        spec = resource["spec"]
        for version in spec["versions"]:
            if not version["served"]:
                continue
            schema = version["schema"]["openAPIV3Schema"]
            # Istio declares just spec/status. The API server also accepts
            # Kubernetes TypeMeta and ObjectMeta for every custom resource.
            props = schema.setdefault("properties", {})
            props["apiVersion"] = {"enum": [spec["group"] + "/" + version["name"]]}
            props["kind"] = {"enum": [spec["names"]["kind"]]}
            schema["required"] = sorted(set(schema.get("required", [])) | {"apiVersion", "kind", "metadata", "spec"})
            strict(schema)
            schema["properties"]["metadata"] = {
                "$ref": "#/components/schemas/io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"}
            schema["components"] = components
            save(spec["group"], spec["names"]["kind"], version["name"], schema)


def conform(schemas, files):
    subprocess.run([KUBE, "-strict", "-summary", "-exit-on-error", "-kubernetes-version", K8S,
                    "-schema-location", str(schemas / "{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"),
                    "-schema-location", "default", *map(str, files)], check=True)


def helm_release(app, env, dest):
    source = app["source"]
    chart = Path(source["path"])
    helm = source["helm"]
    namespace = app["destination"]["namespace"]
    assert helm["valueFiles"] == [f"../values-{env}.yaml"]
    flags = ["--namespace", namespace, "--kube-version", K8S]
    for file in helm["valueFiles"]:
        flags += ["-f", str(chart / file)]
    for p in helm["parameters"]:
        flags += ["--set-string", p["name"] + "=" + p["value"]]
    subprocess.run([HELM, "lint", str(chart), *flags], check=True)
    dest.write_bytes(subprocess.check_output([HELM, "template", helm["releaseName"], str(chart), *flags]))
    return read(dest)


def by_name(items, kind):
    return {x["metadata"]["name"]: x for x in items if x["kind"] == kind}


def verify_applications(env, directory, monitoring):
    argo_files = sorted(Path("deploy/argocd", env).glob("*.yaml"))
    argo = read(*argo_files)
    projects = by_name(argo, "AppProject")
    apps = by_name(argo, "Application")
    assert set(apps) == set(projects) == {"likes", "likes-edge", "likes-monitoring"}
    files = argo_files + monitoring
    resources = []
    for name, app in apps.items():
        spec = app["spec"]
        project = projects[spec["project"]]["spec"]
        source = spec["source"]
        assert project["sourceRepos"] == [GIT] and source["repoURL"] == GIT
        assert source["targetRevision"] == "hw4-operations"
        assert project["destinations"] == [spec["destination"]]
        assert spec["destination"]["server"] == "https://kubernetes.default.svc"
        assert project["clusterResourceWhitelist"] == []
        assert ("automated" in spec["syncPolicy"]) == (env == "dev")
        if "helm" in source:
            dest = directory / f"{name}.yaml"
            objects = helm_release(spec, env, dest)
            files.append(dest)
        else:
            assert source["path"] == "monitoring" and source["directory"]["recurse"]
            assert source["directory"]["include"] == "{scrape/*.yaml,rules/*.yaml}"
            objects = read(*monitoring)
        assert all(x["metadata"]["namespace"] == spec["destination"]["namespace"] for x in objects)
        allowed = {(x["group"], x["kind"]) for x in project["namespaceResourceWhitelist"]}
        actual = {(x["apiVersion"].rpartition("/")[0], x["kind"]) for x in objects}
        assert actual == allowed, (name, actual ^ allowed)
        resources.extend(objects)
    spec = apps["likes"]["spec"]
    deployment = by_name(resources, "Deployment")["likes-counter-service"]["spec"]
    if env == "prod":
        assert "replicas" not in deployment
        assert spec["ignoreDifferences"] == [dict(group="apps", kind="Deployment", namespace="likes",
                                                 name="likes-counter-service", jsonPointers=["/spec/replicas"])]
        assert "RespectIgnoreDifferences=true" in spec["syncPolicy"]["syncOptions"]
        hpa = by_name(resources, "HorizontalPodAutoscaler")["likes-counter-service"]["spec"]
        assert (hpa["minReplicas"], hpa["maxReplicas"]) == (12, 15)
    else:
        assert deployment["replicas"] == 1 and "ignoreDifferences" not in spec
    return files, resources


def verify_routes(resources):
    services = by_name(resources, "VirtualService")
    expected = {"likes-public": [250, 500, 500, 300],
                "likes-counter-service": [220], "likes-reaction-service": [440, 440, 260, 900]}
    for name, deadlines in expected.items():
        routes = services[name]["spec"]["http"]
        assert [x["timeout"] for x in routes] == [f"{ms}ms" for ms in deadlines]
        assert all(x["retries"] == {"attempts": 0} for x in routes)
        component = "gateway" if name == "likes-public" else name[6:]
        paths = read(Path("api", component + ".openapi.yaml"))[0]["paths"]
        operations = {(method.upper(), path.replace("{video_id}", "Abcd-1234_X"))
                      for path, methods in paths.items() for method in methods}
        if name == "likes-public":
            operations.remove(("POST", "/internal/v1/lifecycle"))
        for route in routes:
            match = route["match"][0]
            uri = match["uri"]
            hits = {op for op in operations if op[0] == match["method"]["exact"] and
                    (uri.get("exact") == op[1] or re.fullmatch(uri.get("regex", ""), op[1]))}
            assert len(hits) == 1, route
            operations -= hits
        assert not operations
    assert services["likes-lifecycle"]["spec"]["tls"][0]["route"][0]["destination"]["port"]["number"] == 8443
    assert by_name(resources, "PeerAuthentication")["likes-strict"]["spec"]["mtls"]["mode"] == "STRICT"


def verify_scrapes(resources, platform, env):
    prom, = by_name(platform, "Prometheus").values()
    spec = prom["spec"]
    assert "additionalScrapeConfigs" not in spec
    assert spec["retention"] == ("35d" if env == "prod" else "3d")
    assert spec["alerting"]["alertmanagers"][0]["name"] == "alertmanager"
    for kind, prefix in [("PodMonitor", "podMonitor"), ("PrometheusRule", "rule")]:
        labels = spec[prefix + "Selector"]["matchLabels"]
        namespace = spec[prefix + "NamespaceSelector"]["matchLabels"]["kubernetes.io/metadata.name"]
        for obj in by_name(resources, kind).values():
            assert obj["metadata"]["namespace"] == namespace
            assert labels.items() <= obj["metadata"]["labels"].items()
    ingress = by_name(platform, "Deployment")["istio-ingressgateway"]["spec"]["template"]
    for kind in ("Gateway", "Telemetry"):
        item, = by_name(resources, kind).values()
        selector = item["spec"]["selector"]
        assert selector.get("matchLabels", selector).items() <= ingress["metadata"]["labels"].items()
    pods = [("istio-ingress", ingress)] + [
        ("likes", d["spec"]["template"]) for d in by_name(resources, "Deployment").values()]
    assert len(pods) == 5
    for ns, pod in pods:
        labels = pod["metadata"]["labels"]
        targets = []
        for mon in by_name(resources, "PodMonitor").values():
            m = mon["spec"]
            sel = m["selector"]
            if ns not in m["namespaceSelector"]["matchNames"] or not sel["matchLabels"].items() <= labels.items():
                continue
            if any(labels.get(e["key"]) not in e["values"] for e in sel.get("matchExpressions", [])):
                continue
            ep, = m["podMetricsEndpoints"]
            assert ep["interval"] == "15s" and ep["path"] == "/stats/prometheus"
            ports = [p for c in pod["spec"]["containers"] for p in c["ports"] if p["name"] == ep["port"]]
            port, = ports
            targets.append(port["containerPort"])
            if ns == "likes":
                assert pod["metadata"]["annotations"]["prometheus.istio.io/merge-metrics"] == "true"
                assert any(r.get("targetLabel") == "__address__" and r["replacement"].endswith(":15020")
                           for r in ep["relabelings"])
        assert targets == ([9091] if ns == "likes" else [15090]), (ns, targets)


def verify_rules(directory, files):
    tests = sorted(Path("scripts/tests").glob("*.test.yaml"))
    for path in files:
        rule, = read(path)
        assert rule["kind"] == "PrometheusRule"
        dest = directory / f"{path.stem}.rules.yaml"
        dest.write_text(yaml.safe_dump(rule["spec"], allow_unicode=True, sort_keys=False))
        subprocess.run([PROM, "check", "rules", str(dest)], check=True)
        if path.stem == "s2":
            # The boundary tests supply the 15-minute records as inputs. Running
            # their producers too would write two samples at the same time.
            group, = (g for g in rule["spec"]["groups"] if g["name"] == "likes.s2.calendar")
            records = [r for r in group["rules"] if not r["record"].endswith(":increase15m")]
            fixture = {"groups": [{**group, "rules": records}]}
            (directory / "calendar.rules.yaml").write_text(yaml.safe_dump(fixture))
    assert files and tests
    for path in tests:
        subprocess.run([PROM, "test", "rules", str(shutil.copy(path, directory))], check=True)


def main(out):
    os.chdir(ROOT)
    if not __debug__:
        raise RuntimeError("Run without Python -O")
    out.mkdir(parents=True, exist_ok=True)
    platform = out / "platform"
    subprocess.run(["bash", "scripts/check-platform.sh"], check=True,
                   env={**os.environ, "PYTHON_BIN": sys.executable, "PLATFORM_RENDER_DIR": str(platform)})
    sources = out / "sources"
    get_sources(sources)
    rules = sorted(Path("monitoring/rules").glob("*.yaml"))
    monitoring = sorted(Path("monitoring/scrape").glob("*.yaml")) + rules
    chart_keys = json.loads(Path("infra/platform/releases.json").read_text())["releases"]
    for env in ["dev", "prod"]:
        folder = out / env
        folder.mkdir(exist_ok=True)
        platform_files = [platform / env / (key + ".yaml") for key in chart_keys]
        manifests = read(*platform_files)
        make_schemas(folder / "schemas", sources, manifests)
        files, resources = verify_applications(env, folder, monitoring)
        print(env, "full platform, chart releases, Argo CD and monitoring", flush=True)
        conform(folder / "schemas", platform_files + files)
        verify_routes(resources)
        verify_scrapes(resources, manifests, env)
    verify_rules(out, rules)
    print("All operation checks passed.")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="likes-hw4-") as tmp:
        main(Path(os.environ.get("CHECK_DIR", tmp)).resolve())
