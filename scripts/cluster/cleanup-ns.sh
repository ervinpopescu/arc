#!/usr/bin/env bash
# Force-delete all unfinalized resources in a given namespace.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
for lib in load-config k8s-lock; do
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/../lib/$lib.sh"
done
load_project_config "$SCRIPT_DIR/../.."

NAMESPACE="${1:-}"
KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"
kubectl() { command kubectl --context "$KUBE_CONTEXT" "$@"; }
[[ -n "$NAMESPACE" ]] || { echo "Usage: $0 <namespace>"; exit 1; }

if ! ns_info=$(kubectl get ns "$NAMESPACE" --ignore-not-found -o jsonpath='{.metadata.name}|{.status.phase}' 2>&1); then
  echo "ERROR: cannot verify namespace '$NAMESPACE'; refusing cleanup." >&2
  echo "$ns_info" >&2; exit 1
fi
[[ -n "$ns_info" ]] || { echo " Namespace '$NAMESPACE' is already absent."; exit 0; }
IFS='|' read -r _ ns_phase <<<"$ns_info"
if [[ "$ns_phase" == "Terminating" ]]; then
  echo " Namespace '$NAMESPACE' is already Terminating; skipping namespace-scoped lock."
elif [[ "${ARC_TOOL_LOCK_HELD:-false}" != true ]]; then
  acquire_tool_lock "$NAMESPACE" namespace-cleanup
fi

read -rp "  Are you sure you want to FORCE cleanup namespace '$NAMESPACE'? [y/N]: " confirm
[[ "${confirm,,}" == "y" ]] || { echo " Cleanup cancelled."; exit 1; }

RESOURCE_TYPES=$(kubectl api-resources --verbs=list --namespaced -o name)
for resource in $RESOURCE_TYPES; do
  objs=$(kubectl -n "$NAMESPACE" get "$resource" -o name --ignore-not-found) || exit $?
  for obj in $objs; do
    finalizers=$(kubectl -n "$NAMESPACE" get "$obj" -o jsonpath='{.metadata.finalizers}' 2>/dev/null || true)
    if [[ -n "$finalizers" && "$finalizers" != "[]" ]]; then
      kubectl -n "$NAMESPACE" patch "$obj" --type=json -p='[{"op":"remove","path":"/metadata/finalizers"}]' || true
    fi
  done
done

kubectl -n "$NAMESPACE" delete all --all --ignore-not-found
kubectl -n "$NAMESPACE" delete pvc --all --ignore-not-found
kubectl -n "$NAMESPACE" delete configmap --field-selector "metadata.name!=$ARC_TOOL_LOCK_NAME" --ignore-not-found
kubectl -n "$NAMESPACE" delete secret --all --ignore-not-found
kubectl -n "$NAMESPACE" delete serviceaccount --all --ignore-not-found
echo " Cleanup complete for namespace: $NAMESPACE"
