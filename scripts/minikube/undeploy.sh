#!/bin/bash
set -eo pipefail

if [[ "$1" == "" ]]; then
  echo "Usage: $(basename "$0") <path to defaults.sh>"
  exit 1
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/load-config.sh"
load_project_config "$SCRIPT_DIR/../.."
# shellcheck source=/dev/null
source "$1"

KUBE_CONTEXT="${DEFAULT_MINIKUBE_PROFILE:-prod}"
RUNNER_LOCK_NAME="arc-tool-maintenance-lock"
runner_lock_acquired=false
runner_namespace_exists=false

release_runner_lock() {
  local status=$?
  if [[ "$runner_lock_acquired" == true ]]; then
    kubectl --context "$KUBE_CONTEXT" -n "$RUNNER_NAMESPACE" \
      delete configmap "$RUNNER_LOCK_NAME" --ignore-not-found >/dev/null 2>&1 || true
  fi
  return "$status"
}

acquire_runner_lock() {
  local namespace_state
  if ! namespace_state=$(kubectl --context "$KUBE_CONTEXT" get ns "$RUNNER_NAMESPACE" \
    -o name --ignore-not-found 2>&1); then
    echo "ERROR: cannot verify runner namespace '$RUNNER_NAMESPACE'; refusing undeploy." >&2
    echo "$namespace_state" >&2
    return 1
  fi
  # A missing namespace needs no lock and must not be recreated for cleanup.
  [[ -n "$namespace_state" ]] || return 0
  runner_namespace_exists=true
  if ! kubectl --context "$KUBE_CONTEXT" -n "$RUNNER_NAMESPACE" create configmap "$RUNNER_LOCK_NAME" \
    --from-literal=operation=runner-undeploy >/dev/null 2>&1; then
    echo "ERROR: another deployment or maintenance operation holds the tool lock in '$RUNNER_NAMESPACE'." >&2
    return 1
  fi
  runner_lock_acquired=true
  trap release_runner_lock EXIT
}
[ -z "$DEFAULT_ARC_INSTALLATION_NAME" ] && export DEFAULT_ARC_INSTALLATION_NAME="arc"
[ -z "$DEFAULT_ARC_NAMESPACE" ] && export DEFAULT_ARC_NAMESPACE="arc-systems"
[ -z "$DEFAULT_RUNNERSET_INSTALLATION_NAME" ] && export DEFAULT_RUNNERSET_INSTALLATION_NAME="arc-runner-set"
[ -z "$DEFAULT_RUNNERS_NAMESPACE" ] && export DEFAULT_RUNNERS_NAMESPACE="arc-runners"
[ -z "$DEFAULT_SECRET_NAME" ] && export DEFAULT_SECRET_NAME="pre-defined-secret"

# Prompt with default support
prompt() {
  local msg=$1 default=$2 var_name=$3 var
  if [[ -n "${!var_name}" ]]; then
    echo "${!var_name}"
    return
  fi
  if [[ "${FORCE_UNDEPLOY:-false}" == "true" ]]; then
    echo "$default"
    return
  fi
  read -rp "$msg [$default]: " var
  echo "${var:-$default}"
}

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
RUNNER_INSTALLATION_NAME=$(prompt "Helm release name for runner chart" "$DEFAULT_RUNNERSET_INSTALLATION_NAME" "RUNNER_INSTALLATION_NAME")
RUNNER_NAMESPACE=$(prompt "Runners namespace" "$DEFAULT_RUNNERS_NAMESPACE" "RUNNER_NAMESPACE")
SECRET_NAME=$(prompt "Kubernetes secret name" "$DEFAULT_SECRET_NAME" "SECRET_NAME")

# Acquire the shared lock before uninstalling, deleting secrets, or deleting the
# runner namespace. A missing namespace is already clean and needs no lock.
acquire_runner_lock

# Set FORCE_UNDEPLOY=true only for deliberately noninteractive automation.
if [[ "${FORCE_UNDEPLOY:-false}" != "true" ]]; then
  read -rp "Proceed with removing release '$RUNNER_INSTALLATION_NAME', secret '$SECRET_NAME', and namespace '$RUNNER_NAMESPACE'? [y/N]: " confirm
  if [[ "${confirm,,}" != "y" ]]; then
    echo "Undeploy cancelled."
    exit 0
  fi
fi

if [[ "$runner_namespace_exists" == true ]]; then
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
  INSTALLATION_NAME=$(prompt "Helm release name for controller chart" "$DEFAULT_ARC_INSTALLATION_NAME" "INSTALLATION_NAME")
  NAMESPACE=$(prompt "Systems namespace (controller ns)" "$DEFAULT_ARC_NAMESPACE" "NAMESPACE")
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
