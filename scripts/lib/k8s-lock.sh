#!/usr/bin/env bash

readonly ARC_TOOL_LOCK_NAME="arc-tool-maintenance-lock"

acquire_tool_lock() {
  local namespace=$1 operation=$2
  if ! command kubectl --context "$KUBE_CONTEXT" -n "$namespace" create configmap "$ARC_TOOL_LOCK_NAME" \
    --from-literal="operation=$operation" >/dev/null 2>&1; then
    echo "ERROR: another deployment or maintenance operation holds the tool lock in '$namespace'." >&2
    return 1
  fi
  arc_tool_lock_namespace=$namespace
  trap release_tool_lock EXIT
}

release_tool_lock() {
  local status=$?
  command kubectl --context "$KUBE_CONTEXT" -n "$arc_tool_lock_namespace" \
    delete configmap "$ARC_TOOL_LOCK_NAME" --ignore-not-found >/dev/null 2>&1 || true
  return "$status"
}

# A missing ARC API is expected after a partial or complete uninstall. Match
# discovery errors explicitly so a failed read cannot authorize maintenance.
arc_runner_api_missing() {
  local diagnostic=${1,,}
  case "${diagnostic#error: }" in
    "the server doesn't have a resource type "*|"no matches for kind "*) return 0 ;;
    *) return 1 ;;
  esac
}
