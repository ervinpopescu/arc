#!/bin/bash
set -eo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/load-config.sh"
load_project_config "$SCRIPT_DIR/../.."

NAMESPACE="qtile-runners"
POD_NAME="debug"
KUBE_CONTEXT="${DEFAULT_MINIKUBE_PROFILE:-prod}"
LOCK_NAME="arc-tool-maintenance-lock"
lock_acquired=false
kubectl() { command kubectl --context "$KUBE_CONTEXT" "$@"; }

release_lock() {
  local status=$?
  if [[ "$lock_acquired" == true ]]; then
    kubectl -n "$NAMESPACE" delete configmap "$LOCK_NAME" --ignore-not-found >/dev/null 2>&1 || true
  fi
  return "$status"
}

namespace_state=$(kubectl get ns "$NAMESPACE" -o name --ignore-not-found 2>&1) || {
  echo "ERROR: cannot verify namespace '$NAMESPACE'; refusing tool cleanup." >&2
  echo "$namespace_state" >&2
  exit 1
}
if [[ -z "$namespace_state" ]]; then
  echo " Namespace '$NAMESPACE' is already absent."
  exit 0
fi

if kubectl -n "$NAMESPACE" create configmap "$LOCK_NAME" \
  --from-literal=operation=tool-cleanup >/dev/null 2>&1; then
  lock_acquired=true
  trap release_lock EXIT
else
  echo "ERROR: another deployment or maintenance operation holds the tool lock in '$NAMESPACE'." >&2
  exit 1
fi

ensure_idle() {
  # A live scale set can recreate pods between checks. The cluster-side lock
  # prevents repository deployment paths from proceeding while this runs.
  local scale_sets active_pods pod
  if ! scale_sets=$(kubectl -n "$NAMESPACE" get autoscalingrunnerset -o name --ignore-not-found 2>/dev/null); then
    echo "ERROR: cannot verify qtile runner scale sets; refusing tool cleanup." >&2
    return 1
  fi
  if [[ -n "$scale_sets" ]]; then
    echo "ERROR: qtile runner scale set is still installed; undeploy it before clearing shared tools." >&2
    return 1
  fi
  if ! active_pods=$(kubectl -n "$NAMESPACE" get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null); then
    echo "ERROR: cannot verify runner pods; refusing tool cleanup." >&2
    return 1
  fi
  while IFS= read -r pod; do
    if [[ -n "$pod" && "$pod" != "$POD_NAME" ]]; then
      echo "ERROR: runner pod '$pod' is present; wait for it to finish before clearing shared tools." >&2
      return 1
    fi
  done <<< "$active_pods"
}

ensure_idle
read -rp "  Are you sure you want to delete ALL data in /opt/hostedtoolcache and remove the debug pod? [y/N]: " confirm
if [[ "${confirm,,}" != "y" ]]; then
  echo " Cleanup cancelled."
  exit 0
fi

# Revalidate after confirmation immediately before the destructive operation.
ensure_idle

echo " Cleaning up Qtile tools data..."

# Check if debug pod is running to perform cleanup
if kubectl -n "$NAMESPACE" get pod "$POD_NAME" >/dev/null 2>&1; then
    echo "  Clearing /opt/hostedtoolcache contents..."
    kubectl -n "$NAMESPACE" exec "$POD_NAME" -- bash -c "rm -rf /opt/hostedtoolcache/*"
    echo " Deleting debug pod..."
    kubectl -n "$NAMESPACE" delete pod "$POD_NAME"
    echo " Data cleanup finished."
else
    echo "  Debug pod not found. Cannot clean persistent data safely."
    echo " Start the tools first or use a temporary pod to clear the PVC."
fi
