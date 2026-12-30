#!/usr/bin/env bash
# Create tool-cache PVC if absent, or preserve compatible RWO/legacy RWX claim.
ensure_tool_cache_pvc() {
  local pvc_yaml=$1 expected_ns=${2:-}
  local pvc_name pvc_ns desired_storage existing_info existing_name existing_storage existing_modes
  pvc_name=$(awk '$1 == "name:" { print $2; exit }' "$pvc_yaml" | tr -d "\"'")
  pvc_ns=$(awk '$1 == "namespace:" { print $2; exit }' "$pvc_yaml" | tr -d "\"'")
  desired_storage=$(awk '$1 == "storage:" { print $2; exit }' "$pvc_yaml" | tr -d "\"'")
  [[ -n "$pvc_name" && -n "$pvc_ns" && -n "$desired_storage" ]] || {
    echo "ERROR: could not parse PVC name, namespace, or storage from '$pvc_yaml'." >&2; return 1
  }
  [[ -z "$expected_ns" || "$pvc_ns" == "$expected_ns" ]] || {
    echo "ERROR: PVC '$pvc_yaml' targets namespace '$pvc_ns', expected '$expected_ns'." >&2; return 1
  }
  if ! existing_info=$(command kubectl --context "$KUBE_CONTEXT" -n "$pvc_ns" get pvc "$pvc_name" \
    --ignore-not-found -o jsonpath='{.metadata.name}|{.spec.resources.requests.storage}|{.spec.accessModes[*]}' 2>&1); then
    echo "ERROR: cannot verify tool-cache PVC '$pvc_ns/$pvc_name': $existing_info" >&2; return 1
  fi
  if [[ -z "$existing_info" ]]; then
    command kubectl --context "$KUBE_CONTEXT" apply -f "$pvc_yaml"; return 0
  fi
  IFS='|' read -r existing_name existing_storage existing_modes <<<"$existing_info"
  [[ "$existing_name" == "$pvc_name" ]] || {
    echo "ERROR: unexpected PVC lookup output for '$pvc_ns/$pvc_name': $existing_info" >&2; return 1
  }
  if [[ "$existing_storage" == "$desired_storage" ]] && \
     [[ "$existing_modes" == "ReadWriteOnce" || "$existing_modes" == "ReadWriteMany" ]]; then
    echo "Preserving existing tool-cache PVC '$pvc_ns/$pvc_name' ($existing_storage, $existing_modes)."
    return 0
  fi
  echo "ERROR: existing PVC '$pvc_ns/$pvc_name' ($existing_storage, ${existing_modes:-unknown}) is incompatible with '$pvc_yaml' ($desired_storage, ReadWriteOnce)." >&2
  return 1
}
