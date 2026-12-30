#!/bin/bash
set -eo pipefail

if [[ "$1" == "" ]]; then
  echo "Usage: $(basename "$0") <path to defaults.sh>"
  exit 1
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/load-config.sh"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/k8s-lock.sh"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/k8s-pvc.sh"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/k8s-deploy.sh"
load_project_config "$SCRIPT_DIR/../.."
# shellcheck source=/dev/null
source "$1"

export MINIKUBE_HOME="${MINIKUBE_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/minikube}"

KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"
# --- Cluster bootstrap ---
# Cluster bootstrap is owned by the `ensure-cluster` Make target.  Running
# `minikube start` here on an already-up cluster triggers minikube's
# "Updating the running VM" pass, which fires bursts of parallel SSH
# connections; on fresh ISOs that have OpenSSH's PerSourcePenalties enabled
# (default in 9.8+), some of those handshakes get throttled and the join
# step fails with "ssh: handshake failed: connection reset by peer".  We
# instead require the cluster to already be up and bail out otherwise.
require_cluster_reachable() {
  if ! kubectl --context "$KUBE_CONTEXT" version --request-timeout=5s >/dev/null 2>&1; then
    echo "ERROR: cluster '$KUBE_CONTEXT' is not reachable."
    echo "       Run 'make ensure-cluster' first (or 'make deploy-base' which depends on it)."
    exit 1
  fi
  echo "Cluster '$KUBE_CONTEXT' reachable."
  echo
}

# --- Multi-node setup ---
ensure_nodes() {
  local desired="${MIN_NODES:-1}"
  local profile="$KUBE_CONTEXT"
  local cni="${MINIKUBE_CNI:-}"

  if [[ "$desired" -le 1 ]]; then
    return
  fi

  if [[ -z "$cni" ]]; then
    echo "ERROR: MIN_NODES=$desired requires MINIKUBE_CNI to be set (e.g. calico, flannel, cilium)."
    echo "       Cross-node pod networking does not work with the default kindnet CNI."
    exit 1
  fi

  echo "Ensuring minikube has $desired node(s) (profile: $profile, CNI: $cni)..."

  # Verify the running cluster was started with a compatible CNI by checking for the CNI daemonset.
  if ! kubectl --context "$KUBE_CONTEXT" get daemonset -n kube-system 2>/dev/null | grep -Fi -- "$cni" >/dev/null; then
    echo "WARNING: CNI daemonset for '$cni' not found in kube-system."
    echo "         If this cluster was started without --cni=$cni, cross-node networking may fail."
    echo "         To fix: minikube delete -p $profile && minikube start -p $profile --cni=$cni"
    echo
  fi

  local current
  current=$(minikube node list -p "$profile" 2>/dev/null | grep -c "." || true)

  while [[ "$current" -lt "$desired" ]]; do
    echo "   Adding node $((current + 1))..."
    minikube node add -p "$profile"
    ((current++))
  done

  echo "   Node count: $current"
  echo
}

require_cluster_reachable
ensure_nodes
# Ensure the worker selector used by the Qtile runner set matches actual
# non-control-plane nodes before any runner scale set is installed.
./scripts/minikube/label-runner-nodes.py "$KUBE_CONTEXT"

# --- Helm registry auth ---
if [[ -n "$GITHUB_TOKEN" ]]; then
  echo "Logging into ghcr.io for Helm..."
  printf '%s\n' "$GITHUB_TOKEN" | helm registry login ghcr.io --username "$(git config user.name 2>/dev/null || echo x-token)" --password-stdin 2>&1
  echo
fi

# Ensure helm-diff plugin is installed from a reviewed immutable commit.
HELM_DIFF_REPOSITORY="https://github.com/databus23/helm-diff.git"
HELM_DIFF_COMMIT="ed6db7c19050363b8b8d79ae6b63bbc693cdedfa"
if ! helm plugin list | grep -F "diff" >/dev/null; then
  echo " Installing helm-diff plugin at $HELM_DIFF_COMMIT..."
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

# Helm wrapper for idempotent installs with change detection
helm_install() {
  local name=$1 ns=$2 chart=$3 values=${4:-} extra_args=${5:-}

  echo "Checking release: $name in namespace: $ns"

  if helm --kube-context "$KUBE_CONTEXT" status "$name" -n "$ns" >/dev/null 2>&1; then
    if [[ "$FORCE_UPGRADE" == "true" ]]; then
      echo "  Forcing upgrade as requested..."
    else
      # Check for changes using helm-diff
      echo "  Checking for changes..."
      local diff_status
      # shellcheck disable=SC2086
      if helm --kube-context "$KUBE_CONTEXT" diff upgrade "$name" "$chart" \
        --namespace "$ns" \
        --version "$ARC_CHART_VERSION" \
        ${values:+--values "$values"} \
        $extra_args \
        --detailed-exitcode >/dev/null 2>&1; then
        diff_status=0
      else
        diff_status=$?
      fi

      case "$diff_status" in
        0)
          echo "   No changes detected. Skipping upgrade."
          echo
          return
          ;;
        2)
          echo "   Changes detected. Upgrading..."
          ;;
        *)
          echo "   Helm diff failed with status $diff_status. Aborting upgrade." >&2
          return "$diff_status"
          ;;
      esac
    fi
  else
    echo "   Release does not exist. Installing..."
  fi

  echo "  Chart: $chart"
  if [[ -n "$values" ]]; then
    echo "  Values: $values"
  fi

  # shellcheck disable=SC2086
  helm --kube-context "$KUBE_CONTEXT" upgrade --install "$name" \
    --namespace "$ns" \
    --create-namespace \
    --version "$ARC_CHART_VERSION" \
    ${values:+--values "$values"} \
    "$chart" \
    --wait \
    --timeout 15m0s \
    $extra_args
  echo
}

# --- CoreDNS configuration ---
configure_coredns() {
  echo "Configuring CoreDNS..."

  # Derive the host gateway IP from the minikube profile's network
  local profile="$KUBE_CONTEXT"
  local gateway
  gateway=$(minikube ssh -p "$profile" -- ip route show default 2>/dev/null </dev/null | awk '/default/ {print $3; exit}' || true)
  if [[ -z "$gateway" ]]; then
    echo "   Could not determine minikube gateway IP. Skipping CoreDNS config."
    echo
    return
  fi

  local current
  current=$(kubectl --context "$KUBE_CONTEXT" get configmap coredns -n kube-system -o jsonpath='{.data.Corefile}')

  if grep -Fq "prefetch 10" <<<"$current"; then
    echo "   CoreDNS already configured. Skipping."
    echo
    return
  fi

  echo "   Applying CoreDNS changes (gateway: $gateway)..."
  kubectl --context "$KUBE_CONTEXT" get configmap coredns -n kube-system -o json \
    | python3 -c "
import json, sys, re
cm = json.load(sys.stdin)
cf = cm['data']['Corefile']
gateway = sys.argv[1]
# Replace forward block (with or without existing options block)
cf = re.sub(
  r'forward\s+\.\s+\S+(\s*\{[^}]*\})?',
  'forward . ' + gateway + ' {\n        max_concurrent 1000\n    }',
  cf,
  flags=re.DOTALL
)
# Replace cache block
cf = re.sub(
  r'cache\s+\d+(\s*\{[^}]*\})?',
  'cache 3600 {\n        disable success cluster.local\n        disable denial cluster.local\n        prefetch 10\n    }',
  cf,
  flags=re.DOTALL
)
cm['data']['Corefile'] = cf
print(json.dumps(cm))
" "$gateway" | kubectl --context "$KUBE_CONTEXT" apply -f -

  kubectl --context "$KUBE_CONTEXT" rollout restart deployment/coredns -n kube-system
  kubectl --context "$KUBE_CONTEXT" rollout status deployment/coredns -n kube-system --timeout=60s
  echo
}

configure_coredns

# --- Controller chart ---
INSTALLATION_NAME=$(prompt "Helm release name for controller chart" "$DEFAULT_ARC_INSTALLATION_NAME" "INSTALLATION_NAME")
NAMESPACE=$(prompt "Systems namespace (controller ns)" "$DEFAULT_ARC_NAMESPACE" "NAMESPACE")
RUNNER_INSTALLATION_NAME=$(prompt "Helm release name for runner chart" "$DEFAULT_RUNNERSET_INSTALLATION_NAME" "RUNNER_INSTALLATION_NAME")
RUNNER_NAMESPACE=$(prompt "Runners namespace" "$DEFAULT_RUNNERS_NAMESPACE" "RUNNER_NAMESPACE")
OVERRIDES_PATH=$(prompt "Overrides path" "$DEFAULT_OVERRIDES_PATH" "OVERRIDES_PATH")
validate_runner_namespace "$RUNNER_NAMESPACE" "$OVERRIDES_PATH" "${TOOLCACHE_PVC_YAML:-}"

helm_install "$INSTALLATION_NAME" "$NAMESPACE" \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller \
  "" \
  "--set nodeSelector.node-role=system"

# --- Runner chart ---
kubectl --context "$KUBE_CONTEXT" get ns "$RUNNER_NAMESPACE" >/dev/null 2>&1 || kubectl --context "$KUBE_CONTEXT" create ns "$RUNNER_NAMESPACE"
acquire_tool_lock "$RUNNER_NAMESPACE" runner-deploy

# The runner values mount this PVC, so it must exist in the runner namespace before
# the scale set creates any runner pods. Runner sets without a tool cache do not
# require a PVC (for example, job-applier).
if [[ -n "${TOOLCACHE_PVC_YAML:-}" ]]; then
  echo "Applying tool-cache PVC..."
  ensure_tool_cache_pvc "$TOOLCACHE_PVC_YAML" "$RUNNER_NAMESPACE"
  echo
fi

# --- GitHub PAT secret ---
if [[ -z "$GITHUB_TOKEN" ]]; then
  read -rsp "GitHub PAT: " GITHUB_TOKEN
  echo
fi
SECRET_NAME=$(prompt "Kubernetes secret name" "$DEFAULT_SECRET_NAME" "SECRET_NAME")

apply_github_secret "$SECRET_NAME" "$RUNNER_NAMESPACE"
echo "Created/updated secret: ${SECRET_NAME} in namespace ${RUNNER_NAMESPACE}"
echo

# --- Runner values override ---
helm_install "$RUNNER_INSTALLATION_NAME" "$RUNNER_NAMESPACE" \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
  "$OVERRIDES_PATH" \
  "--set githubConfigSecret=$SECRET_NAME"

# --- Dynamic VPA Deployment (Shadow Deployment Workaround) ---
echo " Deploying VPA Shadow Deployment for $RUNNER_INSTALLATION_NAME..."

kubectl --context "$KUBE_CONTEXT" apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${RUNNER_INSTALLATION_NAME}-vpa-shadow
  namespace: ${RUNNER_NAMESPACE}
spec:
  replicas: 0
  selector:
    matchLabels:
      actions.github.com/scale-set-name: ${RUNNER_INSTALLATION_NAME}
      app.kubernetes.io/component: runner
  template:
    metadata:
      labels:
        actions.github.com/scale-set-name: ${RUNNER_INSTALLATION_NAME}
        app.kubernetes.io/component: runner
    spec:
      nodeSelector:
        node-role: worker
      containers:
        - name: runner
          image: busybox
EOF

echo " Deploying VPA targeting Shadow Deployment..."
export RUNNER_INSTALLATION_NAME RUNNER_NAMESPACE
envsubst < "./runners/base/manifests/vpa-runners.yaml" | kubectl --context "$KUBE_CONTEXT" apply -f -
