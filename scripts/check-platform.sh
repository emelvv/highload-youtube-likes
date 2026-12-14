#!/usr/bin/env bash
# Local verification. No backend login, apply, cluster or cloud resource is needed.
set -euo pipefail

project_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$project_root"

tofu_bin=${TOFU_BIN:-tofu}
helm_bin=${HELM_BIN:-helm}
schema_bin=${KUBECONFORM_BIN:-kubeconform}
python_bin=${PYTHON_BIN:-python3}
schema_version=1.34.0
istio_schemas='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

export TF_IN_AUTOMATION=1
for root in infra/terraform infra/platform; do
  "$tofu_bin" -chdir="$root" fmt -check -recursive
  "$tofu_bin" -chdir="$root" init -backend=false -input=false -no-color
  "$tofu_bin" -chdir="$root" validate -no-color
done

for environment in dev prod; do
  values="deploy/values-$environment.yaml"
  "$helm_bin" lint deploy/likes -f "$values"
  "$helm_bin" template likes deploy/likes --namespace likes --kube-version "$schema_version" -f "$values" |
    "$schema_bin" -strict -summary -kubernetes-version "$schema_version" \
      -schema-location default -schema-location "$istio_schemas"
done

bash scripts/check-platform-helm.sh
bash -n infra/postgres/bootstrap.sh
"$python_bin" scripts/check_postgres_config.py
"$python_bin" scripts/capacity.py
