#!/bin/bash
set -eo pipefail

echo " Linting Helm manifests..."

# Create a temp directory for the chart
TEMP_CHART_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_CHART_DIR"' EXIT

# Pull the reviewed chart version used by deploy scripts and verify parity.
ARC_CHART_VERSION=$(sed -n 's/^readonly ARC_CHART_VERSION="\([^"]*\)"$/\1/p' scripts/cluster/deploy.sh)
MINIKUBE_ARC_CHART_VERSION=$(sed -n 's/^readonly ARC_CHART_VERSION="\([^"]*\)"$/\1/p' scripts/minikube/deploy.sh)
if [[ -z "$ARC_CHART_VERSION" || -z "$MINIKUBE_ARC_CHART_VERSION" ]]; then
    echo " ARC chart version is not pinned in deploy.sh." >&2
    exit 1
fi
if [[ "$ARC_CHART_VERSION" != "$MINIKUBE_ARC_CHART_VERSION" ]]; then
    echo " ARC chart version mismatch: cluster=$ARC_CHART_VERSION vs minikube=$MINIKUBE_ARC_CHART_VERSION." >&2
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
for deploy_script in scripts/cluster/deploy.sh scripts/minikube/deploy.sh; do
    pvc_apply_line=$(awk '/(kubectl|ensure_tool_cache_pvc)/ && /TOOLCACHE_PVC_YAML/ { print NR; exit }' "$deploy_script")
    runner_install_line=$(grep -nF "helm_install \"\$RUNNER_INSTALLATION_NAME\"" "$deploy_script" | cut -d: -f1 || true)
    if [[ "$base_pvc_namespace" != "$base_runner_namespace" || -z "$pvc_apply_line" || -z "$runner_install_line" || "$pvc_apply_line" -ge "$runner_install_line" ]]; then
        echo " Tool-cache PVC must match the base runner namespace and be applied before the runner chart ($deploy_script)."
        exit 1
    fi
done

# Single-node k3s compatibility: no ReadWriteMany PVCs and no node-role selectors
# in runner manifests, values, or cluster-agnostic deployment scripts.
if grep -rnF 'ReadWriteMany' runners/; then
    echo " ReadWriteMany is not supported on single-node local-path storage; use ReadWriteOnce." >&2
    exit 1
fi
if grep -rnE 'node-role[:=]' runners/ scripts/cluster/; then
    echo " node-role selector is incompatible with single-node clusters." >&2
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

# Kubernetes hooks share the work claim with job pods. Minikube hostpath
# ignores fsGroup, so keep the permission fix with the claim.
for values in runners/*/values.runner-set.yaml; do
    runner=${values#runners/}
    runner=${runner%%/*}
    run_lint "$runner" "$values"
    helm template "$runner" "$CHART_PATH" --values "$values" > /dev/null

    python3 - "$values" <<'PY'
import sys
import yaml

path = sys.argv[1]
spec = yaml.safe_load(open(path, encoding="utf-8"))["template"]["spec"]
work_volumes = [v for v in spec.get("volumes", []) if v["name"] == "work" and "ephemeral" in v]
mount = {"name": "work", "mountPath": "/home/runner/_work"}
chown = ["sudo", "chown", "-R", "1001:123", "/home/runner/_work"]
fixes = [
    c for c in spec.get("initContainers", [])
    if c.get("command") == chown and mount in c.get("volumeMounts", [])
]
mounted = any(
    c["name"] == "runner" and mount in c.get("volumeMounts", [])
    for c in spec["containers"]
)
if not work_volumes or not fixes or not mounted:
    sys.exit(f"{path}: Kubernetes hooks require a work claim, a 1001:123 chown init container, and a runner work mount")

has_empty_dir = any("emptyDir" in v for v in spec.get("volumes", []))
all_containers_limited = all(
    ((c.get("resources") or {}).get("limits") or {}).get("ephemeral-storage")
    for c in spec.get("containers", [])
)
for group in ("initContainers", "containers"):
    for container in spec.get(group, []):
        res = container.get("resources") or {}
        req = (res.get("requests") or {}).get("ephemeral-storage")
        lim = (res.get("limits") or {}).get("ephemeral-storage")
        if not req:
            sys.exit(f"{path}: {group} {container['name']} must set ephemeral-storage requests")
        if has_empty_dir and not lim:
            sys.exit(f"{path}: {group} {container['name']} must set ephemeral-storage requests and limits")
        if not has_empty_dir and group == "initContainers" and lim and not all_containers_limited:
            sys.exit(f"{path}: {group} {container['name']} must not set ephemeral-storage limit without a runner limit")

for volume in spec.get("volumes", []):
    if "emptyDir" in volume:
        empty_dir = volume["emptyDir"]
        size_limit = empty_dir.get("sizeLimit") if isinstance(empty_dir, dict) else None
        if not size_limit:
            sys.exit(f"{path}: emptyDir volume {volume['name']} must set sizeLimit")
PY
done

echo " Verifying VPA infrastructure deployment..."
VPA_DEPLOY_OUTPUT=$(make --no-print-directory -n deploy-vpa)
for component in recommender-deployment updater-deployment; do
    if ! grep -Fq "/$component.yaml" <<<"$VPA_DEPLOY_OUTPUT"; then
        echo "VPA component is not managed by deploy-vpa: $component" >&2
        exit 1
    fi
done

echo " Verifying k3s infrastructure dispatch..."
K3S_INFRA_OUTPUT=$(make --no-print-directory -n CLUSTER_RUNTIME=k3s KUBE_CONTEXT=k3s-prod DEFAULT_MINIKUBE_PROFILE= deploy-infra)
if grep -Fq "minikube " <<<"$K3S_INFRA_OUTPUT"; then
    echo "k3s deploy-infra must not invoke minikube" >&2
    exit 1
fi

echo " Manifests passed linting."
