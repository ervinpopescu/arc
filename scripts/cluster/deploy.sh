#!/bin/bash
set -eo pipefail
[[ -n "${1:-}" ]] || { echo "Usage: $(basename "$0") <path to defaults.sh>"; exit 1; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
for lib in load-config k8s-lock k8s-pvc k8s-deploy; do
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/../lib/$lib.sh"
done
load_project_config "$SCRIPT_DIR/../.."
# shellcheck source=/dev/null
source "$1"

KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"
if ! kubectl --context "$KUBE_CONTEXT" version --request-timeout=5s >/dev/null 2>&1; then
  echo "ERROR: cluster '$KUBE_CONTEXT' is not reachable. Verify KUBECONFIG and KUBE_CONTEXT." >&2
  exit 1
fi
echo "Cluster '$KUBE_CONTEXT' reachable."

if [[ -n "$GITHUB_TOKEN" ]]; then
  printf '%s\n' "$GITHUB_TOKEN" | helm registry login ghcr.io \
    --username "$(git config user.name 2>/dev/null || echo x-token)" --password-stdin 2>&1
fi

HELM_DIFF_REPOSITORY="https://github.com/databus23/helm-diff.git"
HELM_DIFF_COMMIT="ed6db7c19050363b8b8d79ae6b63bbc693cdedfa"
if ! helm plugin list | grep -F "diff" >/dev/null; then
  helm_diff_tmp=$(mktemp -d)
  trap 'rm -rf "$helm_diff_tmp"' EXIT
  git -C "$helm_diff_tmp" init -q
  git -C "$helm_diff_tmp" remote add origin "$HELM_DIFF_REPOSITORY"
  git -C "$helm_diff_tmp" fetch --quiet --depth 1 origin "$HELM_DIFF_COMMIT"
  git -C "$helm_diff_tmp" checkout --quiet FETCH_HEAD
  helm plugin install "$helm_diff_tmp"
  rm -rf "$helm_diff_tmp"
  trap - EXIT
fi

# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/runner-config.sh"
export DEFAULT_OVERRIDES_PATH="${DEFAULT_OVERRIDES_PATH:-./runners/base/values.runner-set.yaml}"
readonly ARC_CHART_VERSION="0.14.2"

helm_install() {
  local name=$1 ns=$2 chart=$3 values=${4:-} extra_args=${5:-} diff_status
  if helm --kube-context "$KUBE_CONTEXT" status "$name" -n "$ns" >/dev/null 2>&1; then
    if [[ "$FORCE_UPGRADE" != "true" ]]; then
      # shellcheck disable=SC2086
      if helm --kube-context "$KUBE_CONTEXT" diff upgrade "$name" "$chart" \
        --namespace "$ns" --version "$ARC_CHART_VERSION" \
        ${values:+--values "$values"} $extra_args --detailed-exitcode >/dev/null 2>&1; then
        diff_status=0
      else
        diff_status=$?
      fi
      case "$diff_status" in
        0) echo "   No changes detected for $name. Skipping upgrade."; return ;;
        2) echo "   Changes detected for $name. Upgrading..." ;;
        *) echo "   Helm diff failed with status $diff_status. Aborting upgrade." >&2; return "$diff_status" ;;
      esac
    fi
  fi
  # shellcheck disable=SC2086
  helm --kube-context "$KUBE_CONTEXT" upgrade --install "$name" \
    --namespace "$ns" --create-namespace --version "$ARC_CHART_VERSION" \
    ${values:+--values "$values"} "$chart" --wait --timeout 15m0s $extra_args
}

# Prompt inputs and validate runner namespace before mutating controller or runner namespaces.
INSTALLATION_NAME=$(prompt "Helm release name for controller chart" "$DEFAULT_ARC_INSTALLATION_NAME" "INSTALLATION_NAME")
NAMESPACE=$(prompt "Systems namespace (controller ns)" "$DEFAULT_ARC_NAMESPACE" "NAMESPACE")
RUNNER_INSTALLATION_NAME=$(prompt "Helm release name for runner chart" "$DEFAULT_RUNNERSET_INSTALLATION_NAME" "RUNNER_INSTALLATION_NAME")
RUNNER_NAMESPACE=$(prompt "Runners namespace" "$DEFAULT_RUNNERS_NAMESPACE" "RUNNER_NAMESPACE")
OVERRIDES_PATH=$(prompt "Overrides path" "$DEFAULT_OVERRIDES_PATH" "OVERRIDES_PATH")
validate_runner_namespace "$RUNNER_NAMESPACE" "$OVERRIDES_PATH" "${TOOLCACHE_PVC_YAML:-}"

helm_install "$INSTALLATION_NAME" "$NAMESPACE" \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller

kubectl --context "$KUBE_CONTEXT" get ns "$RUNNER_NAMESPACE" >/dev/null 2>&1 \
  || kubectl --context "$KUBE_CONTEXT" create ns "$RUNNER_NAMESPACE"
acquire_tool_lock "$RUNNER_NAMESPACE" runner-deploy

if [[ -n "${TOOLCACHE_PVC_YAML:-}" ]]; then
  ensure_tool_cache_pvc "$TOOLCACHE_PVC_YAML" "$RUNNER_NAMESPACE"
fi

if [[ -z "$GITHUB_TOKEN" ]]; then
  read -rsp "GitHub PAT: " GITHUB_TOKEN; echo
fi
SECRET_NAME=$(prompt "Kubernetes secret name" "$DEFAULT_SECRET_NAME" "SECRET_NAME")
apply_github_secret "$SECRET_NAME" "$RUNNER_NAMESPACE"
echo "Created/updated secret: ${SECRET_NAME} in namespace ${RUNNER_NAMESPACE}"

helm_install "$RUNNER_INSTALLATION_NAME" "$RUNNER_NAMESPACE" \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
  "$OVERRIDES_PATH" "--set githubConfigSecret=$SECRET_NAME"

kubectl --context "$KUBE_CONTEXT" apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: { name: "${RUNNER_INSTALLATION_NAME}-vpa-shadow", namespace: "${RUNNER_NAMESPACE}" }
spec:
  replicas: 0
  selector:
    matchLabels: { actions.github.com/scale-set-name: "${RUNNER_INSTALLATION_NAME}", app.kubernetes.io/component: runner }
  template:
    metadata:
      labels: { actions.github.com/scale-set-name: "${RUNNER_INSTALLATION_NAME}", app.kubernetes.io/component: runner }
    spec:
      containers: [{ name: runner, image: busybox }]
EOF

export RUNNER_INSTALLATION_NAME RUNNER_NAMESPACE
envsubst < "$SCRIPT_DIR/../../runners/base/manifests/vpa-runners.yaml" | kubectl --context "$KUBE_CONTEXT" apply -f -
