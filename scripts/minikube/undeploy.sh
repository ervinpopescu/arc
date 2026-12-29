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
load_project_config "$SCRIPT_DIR/../.."
# shellcheck source=/dev/null
source "$1"

KUBE_CONTEXT="${DEFAULT_MINIKUBE_PROFILE:-prod}"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/runner-config.sh"

# Helm's native flag handles an already absent release while preserving all
# other failures and their original status.
helm_uninstall() {
  local name=$1 ns=$2
  echo "Uninstalling Helm release:"
  echo "  Release: $name"
  echo "  Namespace: $ns"
  helm --kube-context "$KUBE_CONTEXT" uninstall "$name" --namespace "$ns" --ignore-not-found
  echo
}

# Delete secret safely
delete_secret() {
  local name=$1 ns=$2
  echo "Deleting secret:"
  echo "  Secret: $name"
  echo "  Namespace: $ns"
  kubectl --context "$KUBE_CONTEXT" delete secret "$name" -n "$ns" --ignore-not-found
  echo
}

# Optionally delete namespace
delete_namespace() {
  local ns=$1
  if [[ "$FORCE_DELETE_NAMESPACE" == "true" ]]; then
    confirm="y"
  else
    read -rp "Do you also want to delete namespace '$ns'? [y/N]: " confirm
  fi

  if [[ "${confirm,,}" == "y" ]]; then
    echo "Deleting namespace $ns..."
    kubectl --context "$KUBE_CONTEXT" delete ns "$ns" --ignore-not-found --timeout 30s || \
      ARC_TOOL_LOCK_HELD=true "$SCRIPT_DIR/cleanup-ns.sh" "$ns"
    echo " Namespace $ns deleted"
  else
    echo " Namespace $ns preserved"
  fi
  echo
}

# --- Runner chart cleanup ---
RUNNER_INSTALLATION_NAME=$(prompt "Helm release name for runner chart" "$DEFAULT_RUNNERSET_INSTALLATION_NAME" "RUNNER_INSTALLATION_NAME" "${FORCE_UNDEPLOY:-false}")
RUNNER_NAMESPACE=$(prompt "Runners namespace" "$DEFAULT_RUNNERS_NAMESPACE" "RUNNER_NAMESPACE" "${FORCE_UNDEPLOY:-false}")
SECRET_NAME=$(prompt "Kubernetes secret name" "$DEFAULT_SECRET_NAME" "SECRET_NAME" "${FORCE_UNDEPLOY:-false}")

# Acquire the shared lock before uninstalling, deleting secrets, or deleting the
# runner namespace. A missing namespace is already clean and needs no lock.
if ! namespace_state=$(kubectl --context "$KUBE_CONTEXT" get ns "$RUNNER_NAMESPACE" \
  -o name --ignore-not-found 2>&1); then
  echo "ERROR: cannot verify runner namespace '$RUNNER_NAMESPACE'; refusing undeploy." >&2
  echo "$namespace_state" >&2
  exit 1
fi
if [[ -n "$namespace_state" ]]; then
  acquire_tool_lock "$RUNNER_NAMESPACE" runner-undeploy
fi

# Set FORCE_UNDEPLOY=true only for deliberately noninteractive automation.
if [[ "${FORCE_UNDEPLOY:-false}" != "true" ]]; then
  read -rp "Proceed with removing release '$RUNNER_INSTALLATION_NAME', secret '$SECRET_NAME', and namespace '$RUNNER_NAMESPACE'? [y/N]: " confirm
  if [[ "${confirm,,}" != "y" ]]; then
    echo "Undeploy cancelled."
    exit 0
  fi
fi

if [[ -n "$namespace_state" ]]; then
  helm_uninstall "$RUNNER_INSTALLATION_NAME" "$RUNNER_NAMESPACE"
  kubectl --context "$KUBE_CONTEXT" wait \
    --for=delete "autoscalingrunnerset/$RUNNER_INSTALLATION_NAME" \
    -n "$RUNNER_NAMESPACE" --timeout=60s --ignore-not-found
  delete_secret "$SECRET_NAME" "$RUNNER_NAMESPACE"
  delete_namespace "$RUNNER_NAMESPACE"
else
  echo " Runner namespace '$RUNNER_NAMESPACE' is already absent."
fi

# The controller is shared by all runner sets and is preserved by default.
# Set REMOVE_CONTROLLER=true only for an explicitly confirmed standalone removal.
if [[ "${REMOVE_CONTROLLER:-false}" == "true" ]]; then
  INSTALLATION_NAME=$(prompt "Helm release name for controller chart" "$DEFAULT_ARC_INSTALLATION_NAME" "INSTALLATION_NAME" "${FORCE_UNDEPLOY:-false}")
  NAMESPACE=$(prompt "Systems namespace (controller ns)" "$DEFAULT_ARC_NAMESPACE" "NAMESPACE" "${FORCE_UNDEPLOY:-false}")
  if [[ "${FORCE_UNDEPLOY:-false}" != "true" ]]; then
    read -rp "Remove shared controller release '$INSTALLATION_NAME' and namespace '$NAMESPACE'? [y/N]: " controller_confirm
    if [[ "${controller_confirm,,}" != "y" ]]; then
      echo "Shared controller removal cancelled."
      exit 0
    fi
  fi
  helm_uninstall "$INSTALLATION_NAME" "$NAMESPACE"
  delete_namespace "$NAMESPACE"
fi

echo " Uninstall complete."
