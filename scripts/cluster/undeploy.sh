#!/bin/bash
set -eo pipefail
[[ -n "${1:-}" ]] || { echo "Usage: $(basename "$0") <path to defaults.sh>"; exit 1; }

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
for lib in load-config k8s-lock; do
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/../lib/$lib.sh"
done
load_project_config "$SCRIPT_DIR/../.."
# shellcheck source=/dev/null
source "$1"

KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/runner-config.sh"

helm_uninstall() { helm --kube-context "$KUBE_CONTEXT" uninstall "$1" --namespace "$2" --ignore-not-found; }
delete_secret() { kubectl --context "$KUBE_CONTEXT" delete secret "$1" -n "$2" --ignore-not-found; }

delete_namespace() {
  local ns=$1 confirm ns_phase="" remaining_ns=""
  if [[ "$FORCE_DELETE_NAMESPACE" == "true" ]]; then confirm="y"
  else read -rp "Do you also want to delete namespace '$ns'? [y/N]: " confirm; fi
  [[ "${confirm,,}" == "y" ]] || { echo " Namespace $ns preserved"; return 0; }
  echo "Deleting namespace $ns..."
  if ! kubectl --context "$KUBE_CONTEXT" delete ns "$ns" --ignore-not-found --timeout 30s; then
    if ! ns_phase=$(kubectl --context "$KUBE_CONTEXT" get ns "$ns" --ignore-not-found -o jsonpath='{.status.phase}' 2>&1); then
      echo "ERROR: failed to inspect namespace '$ns' after delete failure: $ns_phase" >&2; return 1
    fi
    if [[ "$ns_phase" != "Terminating" ]]; then
      echo "ERROR: namespace '$ns' deletion failed (phase: ${ns_phase:-unknown}); refusing force cleanup." >&2; return 1
    fi
    ARC_TOOL_LOCK_HELD=true KUBE_CONTEXT="$KUBE_CONTEXT" "$SCRIPT_DIR/cleanup-ns.sh" "$ns"
    kubectl --context "$KUBE_CONTEXT" wait --for=delete "ns/$ns" --timeout=30s
  fi
  if ! remaining_ns=$(kubectl --context "$KUBE_CONTEXT" get ns "$ns" --ignore-not-found -o name 2>&1); then
    echo "ERROR: failed to verify deletion of namespace '$ns': $remaining_ns" >&2; return 1
  fi
  [[ -z "$remaining_ns" ]] || { echo "ERROR: namespace '$ns' still exists after deletion." >&2; return 1; }
  echo " Namespace $ns deleted"
}

RUNNER_INSTALLATION_NAME=$(prompt "Helm release name for runner chart" "$DEFAULT_RUNNERSET_INSTALLATION_NAME" "RUNNER_INSTALLATION_NAME" "${FORCE_UNDEPLOY:-false}")
RUNNER_NAMESPACE=$(prompt "Runners namespace" "$DEFAULT_RUNNERS_NAMESPACE" "RUNNER_NAMESPACE" "${FORCE_UNDEPLOY:-false}")
SECRET_NAME=$(prompt "Kubernetes secret name" "$DEFAULT_SECRET_NAME" "SECRET_NAME" "${FORCE_UNDEPLOY:-false}")

if ! namespace_state=$(kubectl --context "$KUBE_CONTEXT" get ns "$RUNNER_NAMESPACE" -o name --ignore-not-found 2>&1); then
  echo "ERROR: cannot verify runner namespace '$RUNNER_NAMESPACE'; refusing undeploy." >&2
  echo "$namespace_state" >&2; exit 1
fi
[[ -z "$namespace_state" ]] || acquire_tool_lock "$RUNNER_NAMESPACE" runner-undeploy

if [[ "${FORCE_UNDEPLOY:-false}" != "true" ]]; then
  read -rp "Proceed with removing release '$RUNNER_INSTALLATION_NAME', secret '$SECRET_NAME', and namespace '$RUNNER_NAMESPACE'? [y/N]: " confirm
  [[ "${confirm,,}" == "y" ]] || { echo "Undeploy cancelled."; exit 0; }
fi

if [[ -n "$namespace_state" ]]; then
  helm_uninstall "$RUNNER_INSTALLATION_NAME" "$RUNNER_NAMESPACE"
  kubectl --context "$KUBE_CONTEXT" wait --for=delete "autoscalingrunnerset/$RUNNER_INSTALLATION_NAME" -n "$RUNNER_NAMESPACE" --timeout=60s
  delete_secret "$SECRET_NAME" "$RUNNER_NAMESPACE"
  delete_namespace "$RUNNER_NAMESPACE"
else
  echo " Runner namespace '$RUNNER_NAMESPACE' is already absent."
fi

if [[ "${REMOVE_CONTROLLER:-false}" == "true" ]]; then
  INSTALLATION_NAME=$(prompt "Helm release name for controller chart" "$DEFAULT_ARC_INSTALLATION_NAME" "INSTALLATION_NAME" "${FORCE_UNDEPLOY:-false}")
  NAMESPACE=$(prompt "Systems namespace (controller ns)" "$DEFAULT_ARC_NAMESPACE" "NAMESPACE" "${FORCE_UNDEPLOY:-false}")
  if [[ "${FORCE_UNDEPLOY:-false}" != "true" ]]; then
    read -rp "Remove shared controller release '$INSTALLATION_NAME' and namespace '$NAMESPACE'? [y/N]: " controller_confirm
    [[ "${controller_confirm,,}" == "y" ]] || { echo "Shared controller removal cancelled."; exit 0; }
  fi
  helm_uninstall "$INSTALLATION_NAME" "$NAMESPACE"
  delete_namespace "$NAMESPACE"
fi
echo " Uninstall complete."
