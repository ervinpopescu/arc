#!/bin/bash
set -eo pipefail

echo " Linting Helm manifests..."

# Create a temp directory for the chart
TEMP_CHART_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_CHART_DIR"' EXIT

# Pull the reviewed chart version used by deploy.sh.
ARC_CHART_VERSION=$(sed -n 's/^readonly ARC_CHART_VERSION="\([^"]*\)"$/\1/p' scripts/minikube/deploy.sh)
if [[ -z "$ARC_CHART_VERSION" ]]; then
    echo " ARC chart version is not pinned in deploy.sh." >&2
    exit 1
fi
echo " Pulling ARC chart version $ARC_CHART_VERSION..."
helm pull oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
    --version "$ARC_CHART_VERSION" -d "$TEMP_CHART_DIR" --untar

CHART_PATH="$TEMP_CHART_DIR/gha-runner-scale-set"

# Regression check: the base runner's tool-cache PVC must be in the same
# namespace as the scale set and applied before its Helm release.
base_pvc_namespace=$(awk '$1 == "namespace:" { print $2; exit }' runners/base/manifests/tool-cache-pvc.yaml)
base_runner_namespace=$(awk -F'"' '/namespaceOverride:/ { print $2; exit }' runners/base/values.runner-set.yaml)
pvc_apply_line=$(grep -nF 'TOOLCACHE_PVC_YAML' scripts/minikube/deploy.sh | grep -F 'kubectl' | cut -d: -f1 | head -1 || true)
runner_install_line=$(grep -nF "helm_install \"\$RUNNER_INSTALLATION_NAME\"" scripts/minikube/deploy.sh | cut -d: -f1 || true)
if [[ "$base_pvc_namespace" != "$base_runner_namespace" || -z "$pvc_apply_line" || -z "$runner_install_line" || "$pvc_apply_line" -ge "$runner_install_line" ]]; then
    echo " Tool-cache PVC must match the base runner namespace and be applied before the runner chart."
    exit 1
fi

# Function to run lint and filter noise
run_lint() {
    local name=$1
    local values=$2
    local lint_output
    local lint_status=0
    echo "--- $name ---"
    # We filter out the "cannot overwrite table with non table" warning as it is a harmless
    # side effect of overriding the default githubConfigSecret map with a string (Variation C).
    if lint_output=$(helm lint "$CHART_PATH" --values "$values" 2>&1); then
        :
    else
        lint_status=$?
    fi
    printf '%s\n' "$lint_output" | sed '/cannot overwrite table with non table for githubConfigSecret/d'
    return "$lint_status"
}

# Check Base Runner
run_lint "Base Runner" "runners/base/values.runner-set.yaml"

# Check Qtile Runner
run_lint "Qtile Runner" "runners/qtile/values.runner-set.yaml"

# Check Laura Web Runner
run_lint "Laura Web Runner" "runners/laura-web/values.runner-set.yaml"

# Regression check: the minikube hostpath provisioner creates the ephemeral work
# volume as root:root and ignores fsGroup, so every runner needs a chown init container.
for values in runners/base/values.runner-set.yaml runners/qtile/values.runner-set.yaml runners/laura-web/values.runner-set.yaml; do
    python3 - "$values" <<'PY'
import sys
import yaml

path = sys.argv[1]
spec = yaml.safe_load(open(path, encoding="utf-8"))["template"]["spec"]
work_volumes = [v for v in spec.get("volumes", []) if v["name"] == "work" and "ephemeral" in v]
fixes = [
    c for c in spec.get("initContainers", [])
    if "chown" in c.get("command", [])
    and {"name": "work", "mountPath": "/home/runner/_work"} in c.get("volumeMounts", [])
]
if work_volumes and not fixes:
    sys.exit(f"{path}: ephemeral work volume has no chown init container")
PY
done

# Template check
echo " Verifying template substitution..."
helm template base "$CHART_PATH" --values runners/base/values.runner-set.yaml > /dev/null
helm template qtile "$CHART_PATH" --values runners/qtile/values.runner-set.yaml > /dev/null
helm template laura-web "$CHART_PATH" --values runners/laura-web/values.runner-set.yaml > /dev/null

echo " Verifying VPA infrastructure deployment..."
VPA_DEPLOY_OUTPUT=$(make --no-print-directory -n deploy-vpa)
for component in recommender-deployment updater-deployment; do
    if ! grep -Fq "/$component.yaml" <<<"$VPA_DEPLOY_OUTPUT"; then
        echo "VPA component is not managed by deploy-vpa: $component" >&2
        exit 1
    fi
done

echo " Manifests passed linting."
