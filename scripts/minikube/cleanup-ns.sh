#!/usr/bin/env bash
# Force-delete all unfinalized resources in a given namespace
# Usage: ./cleanup-namespace.sh <namespace>

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/load-config.sh"
load_project_config "$SCRIPT_DIR/../.."

NAMESPACE="${1:-}"
KUBE_CONTEXT="${DEFAULT_MINIKUBE_PROFILE:-prod}"
LOCK_NAME="arc-tool-maintenance-lock"
lock_acquired=false
kubectl() { command kubectl --context "$KUBE_CONTEXT" "$@"; }
if [[ -z "$NAMESPACE" ]]; then
  echo "Usage: $0 <namespace>"
  exit 1
fi

release_lock() {
  local status=$?
  if [[ "$lock_acquired" == true ]]; then
    kubectl -n "$NAMESPACE" delete configmap "$LOCK_NAME" --ignore-not-found >/dev/null 2>&1 || true
  fi
  return "$status"
}

namespace_state=""
acquire_lock() {
  if ! namespace_state=$(kubectl get ns "$NAMESPACE" -o name --ignore-not-found 2>&1); then
    echo "ERROR: cannot verify namespace '$NAMESPACE'; refusing cleanup." >&2
    echo "$namespace_state" >&2
    return 1
  fi
  [[ -n "$namespace_state" ]] || return 0
  if ! kubectl -n "$NAMESPACE" create configmap "$LOCK_NAME" \
    --from-literal=operation=namespace-cleanup >/dev/null 2>&1; then
    echo "ERROR: another deployment or maintenance operation holds the tool lock in '$NAMESPACE'." >&2
    return 1
  fi
  lock_acquired=true
  trap release_lock EXIT
}

if [[ "${ARC_TOOL_LOCK_HELD:-false}" != true ]]; then
  acquire_lock
else
  if ! namespace_state=$(kubectl get ns "$NAMESPACE" -o name --ignore-not-found 2>&1); then
    echo "ERROR: cannot verify namespace '$NAMESPACE'; refusing cleanup." >&2
    echo "$namespace_state" >&2
    exit 1
  fi
fi
if [[ -z "$namespace_state" ]]; then
  echo " Namespace '$NAMESPACE' is already absent."
  exit 0
fi

read -rp "  Are you sure you want to FORCE cleanup namespace '$NAMESPACE'? [y/N]: " confirm
if [[ "${confirm,,}" != "y" ]]; then
  echo " Cleanup cancelled."
  exit 0
fi

echo " Checking for stuck resources in namespace: $NAMESPACE"

# Get all resource types (excluding non-namespaced types)
RESOURCE_TYPES=$(kubectl api-resources --verbs=list --namespaced -o name | tr '\n' ' ')

for resource in $RESOURCE_TYPES; do
  # Get all objects for this resource in the namespace
  objs=$(kubectl -n "$NAMESPACE" get "$resource" -o name --ignore-not-found)
  for obj in $objs; do
    # Check if it has finalizers
    finalizers=$(kubectl -n "$NAMESPACE" get "$obj" -o jsonpath='{.metadata.finalizers}' 2>/dev/null || true)
    if [[ -n "$finalizers" && "$finalizers" != "[]" ]]; then
      echo "  Removing finalizers from $obj"
      kubectl -n "$NAMESPACE" patch "$obj" --type=json -p='[{"op":"remove","path":"/metadata/finalizers"}]' || true
    fi
  done
done

echo " Deleting all remaining resources in $NAMESPACE..."
kubectl -n "$NAMESPACE" delete all --all --ignore-not-found
kubectl -n "$NAMESPACE" delete pvc --all --ignore-not-found
if [[ "${ARC_TOOL_LOCK_HELD:-false}" == true ]]; then
  kubectl -n "$NAMESPACE" delete configmap --all --ignore-not-found \
    --field-selector "metadata.name!=$LOCK_NAME"
else
  kubectl -n "$NAMESPACE" delete configmap --all --ignore-not-found
fi
kubectl -n "$NAMESPACE" delete secret --all --ignore-not-found
kubectl -n "$NAMESPACE" delete serviceaccount --all --ignore-not-found

echo " Cleanup complete for namespace: $NAMESPACE"
