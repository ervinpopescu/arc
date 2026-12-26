#!/bin/bash
set -euo pipefail

DEFAULTS="${1:-$(dirname "$0")/../../runners/qtile/defaults.sh}"
# shellcheck source=/dev/null
source "$DEFAULTS"

export MINIKUBE_HOME="${MINIKUBE_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/minikube}"

PROFILE="${DEFAULT_MINIKUBE_PROFILE:-prod}"
LOCK_DIR="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}"
exec 9>"$LOCK_DIR/minikube-cleanup-${PROFILE}.lock"
if ! flock -n 9; then
  exit 0
fi

DRY_RUN="${DRY_RUN:-0}"
HOSTPATH_ROOT="${HOSTPATH_ROOT:-/mnt/vda1/hostpath-provisioner}"
DISK_PATH="${DISK_PATH:-/mnt/vda1}"
MIN_AGE_MINUTES="${MIN_AGE_MINUTES:-360}"
IMAGE_PRUNE_THRESHOLD_PERCENT="${IMAGE_PRUNE_THRESHOLD_PERCENT:-60}"
DISK_HIGH_WATER_PERCENT="${DISK_HIGH_WATER_PERCENT:-90}"
FORCE_IMAGE_PRUNE="${FORCE_IMAGE_PRUNE:-0}"
MINIKUBE_COMMAND_TIMEOUT="${MINIKUBE_COMMAND_TIMEOUT:-30s}"
KUBECTL_COMMAND_TIMEOUT="${KUBECTL_COMMAND_TIMEOUT:-30s}"
NODE_COMMAND_TIMEOUT="${NODE_COMMAND_TIMEOUT:-30s}"
NODE_DELETE_TIMEOUT="${NODE_DELETE_TIMEOUT:-15m}"
CLEANUP_BATCH_SIZE="${CLEANUP_BATCH_SIZE:-25}"
MAX_CLEANUP_BATCHES="${MAX_CLEANUP_BATCHES:-20}"
CLEANUP_TIME_BUDGET_SECONDS="${CLEANUP_TIME_BUDGET_SECONDS:-1800}"
STATUS_ATTEMPTS="${STATUS_ATTEMPTS:-4}"
STATUS_RETRY_DELAY_SECONDS="${STATUS_RETRY_DELAY_SECONDS:-15}"

# Paths are interpolated into remote shell commands, so they must be plain.
if [[ ! "$HOSTPATH_ROOT" =~ ^/[A-Za-z0-9._/-]+$ || ! "$DISK_PATH" =~ ^/[A-Za-z0-9._/-]+$ ||
  ! "$MIN_AGE_MINUTES" =~ ^[0-9]+$ || ! "$IMAGE_PRUNE_THRESHOLD_PERCENT" =~ ^[0-9]+$ ||
  ! "$DISK_HIGH_WATER_PERCENT" =~ ^[0-9]+$ || ! "$CLEANUP_BATCH_SIZE" =~ ^[1-9][0-9]*$ ||
  ! "$MAX_CLEANUP_BATCHES" =~ ^[1-9][0-9]*$ || ! "$CLEANUP_TIME_BUDGET_SECONDS" =~ ^[1-9][0-9]*$ ||
  ! "$STATUS_ATTEMPTS" =~ ^[1-9][0-9]*$ || ! "$STATUS_RETRY_DELAY_SECONDS" =~ ^[0-9]+$ ]]; then
  echo "ERROR: HOSTPATH_ROOT and DISK_PATH must be plain absolute paths; the MIN_AGE_MINUTES, percent thresholds, and status retry delay must be integers; the status attempts and cleanup batch settings must be integers at least 1." >&2
  exit 1
fi
run_started_at=$(date +%s)
cleanup_batches=0
if [[ "$DRY_RUN" == 1 ]]; then
  echo "DRY_RUN=1: reporting only; nothing will be removed or pruned."
fi

# minikube status can fail while the cluster is healthy, so node readiness is the fallback signal.
all_nodes_ready() {
  local nodes_json
  nodes_json=$(timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" get nodes -o json 2>/dev/null) || return 1
  jq -e '(.items | length > 0) and all(.items[]; any(.status.conditions[]?; .type == "Ready" and .status == "True"))' <<<"$nodes_json" >/dev/null
}

status_output=""
status_result=0
for (( attempt = 1; attempt <= STATUS_ATTEMPTS; attempt++ )); do
  if status_output=$(timeout "$MINIKUBE_COMMAND_TIMEOUT" minikube status -p "$PROFILE" 2>/dev/null); then
    status_result=0
    break
  else
    status_result=$?
  fi
  (( attempt == STATUS_ATTEMPTS )) || sleep "$STATUS_RETRY_DELAY_SECONDS"
done
if (( status_result == 0 )); then
  if ! grep -q 'host: Running' <<<"$status_output"; then
    echo "Minikube profile '$PROFILE' is not running; skipping node cleanup."
    exit 0
  fi
elif all_nodes_ready; then
  echo "Minikube status for '$PROFILE' failed (exit $status_result) but every node is Ready; continuing with cleanup."
else
  echo "Could not determine Minikube profile '$PROFILE' status (exit $status_result) and nodes are not all Ready; skipping node cleanup."
  exit 0
fi

# Protection is decided from cluster state, so an unreadable API means no deletions at all.
kube_list() {
  timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" get "$@" -o json 2>/dev/null
}
pv_json=""
pvc_json=""
pod_json=""
if ! pv_json=$(kube_list pv) || ! pvc_json=$(kube_list pvc -A) || ! pod_json=$(kube_list pods -A); then
  echo "Could not list PVs, PVCs, or pods for Minikube profile '$PROFILE'; skipping node cleanup."
  exit 0
fi
# Protected refs are hostPath paths (PVs, pods) and "namespace/name" claim keys (PVs, PVCs, pods).
if ! pv_refs=$(jq -r '.items[] | (.spec.hostPath.path // empty), (if .spec.claimRef then "\(.spec.claimRef.namespace)/\(.spec.claimRef.name)" else empty end)' <<<"$pv_json") ||
  ! pvc_refs=$(jq -r '.items[] | "\(.metadata.namespace)/\(.metadata.name)"' <<<"$pvc_json") ||
  ! pod_refs=$(jq -r '.items[] as $pod | $pod.spec.volumes[]? | if .persistentVolumeClaim then "\($pod.metadata.namespace)/\(.persistentVolumeClaim.claimName)" elif .hostPath then .hostPath.path else empty end' <<<"$pod_json"); then
  echo "Could not parse PV, PVC, or pod data; cleanup failed." >&2
  exit 1
fi
protected_refs="$pv_refs"$'\n'"$pvc_refs"$'\n'"$pod_refs"

released_pvs=$(jq -r '.items[] | select(.status.phase == "Released" and .spec.persistentVolumeReclaimPolicy == "Delete") | .metadata.name' <<<"$pv_json")
while IFS= read -r pv_name; do
  [[ -n "$pv_name" ]] || continue
  echo "WARNING: Released PV $pv_name has reclaimPolicy Delete; leaving it and its hostPath data in place for manual review."
done <<<"$released_pvs"

nodes=""
if nodes=$(timeout "$MINIKUBE_COMMAND_TIMEOUT" minikube node list -p "$PROFILE" 2>/dev/null | awk 'NF { print $1 }'); then
  :
else
  node_list_result=$?
  nodes=""
  echo "Could not list nodes for Minikube profile '$PROFILE' (exit $node_list_result); skipping node cleanup."
fi

shell_quote() {
  printf '%q' "$1"
}

# Runs one command on a node with stdin closed so ssh cannot consume caller input.
# minikube ssh ends every output line with CRLF; strip it so parsers see plain LF text. pipefail keeps the command's exit status.
node_run() {
  timeout "$2" minikube ssh -p "$PROFILE" -n "$1" -- "$3" </dev/null | tr -d '\r'
}

is_cleanup_candidate() {
  local path=$1 rel namespace name
  [[ "$path" == "$HOSTPATH_ROOT"/* ]] || return 1
  rel=${path#"$HOSTPATH_ROOT"/}
  [[ "$rel" =~ ^([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)$ ]] || return 1
  namespace=${BASH_REMATCH[1]}
  name=${BASH_REMATCH[2]}
  [[ "$namespace" != . && "$namespace" != .. ]] || return 1
  [[ "$name" == *-runner-*-work && "$name" != tool-cache-runnerset ]]
}

is_protected() {
  grep -Fqx -e "$1" -e "$2" <<<"$protected_refs"
}

# Removes one batch of orphaned dirs in a single node call; a failed batch returns 1 and the caller stops this node.
delete_batch() {
  local node=$1 batch_index=$2 path size_kb batch_kb=0 quoted_paths du_output disk disk_pct _
  local -a paths=("${@:3}") quoted=()
  local -A size_kb_by_path=()
  for path in "${paths[@]}"; do
    quoted+=("$(shell_quote "$path")")
  done
  quoted_paths="${quoted[*]}"
  if [[ "$DRY_RUN" == 1 ]]; then
    if ! du_output=$(node_run "$node" "$NODE_DELETE_TIMEOUT" "sudo du -sk -- $quoted_paths"); then
      echo "WARNING: could not measure batch $batch_index on $node; stopping runner work dir cleanup on $node." >&2
      return 1
    fi
  elif ! du_output=$(node_run "$node" "$NODE_DELETE_TIMEOUT" "sudo du -sk -- $quoted_paths 2>/dev/null; sudo ionice -c 3 nice -n 19 rm -rf --one-file-system -- $quoted_paths"); then
    echo "WARNING: batch $batch_index on $node failed; stopping runner work dir cleanup on $node." >&2
    return 1
  fi
  while IFS=$'\t' read -r size_kb path; do
    size_kb_by_path[$path]=$size_kb
  done <<<"$du_output"
  for path in "${paths[@]}"; do
    size_kb=${size_kb_by_path[$path]:-0}
    batch_kb=$((batch_kb + size_kb))
    if [[ "$DRY_RUN" == 1 ]]; then
      echo "DRY_RUN: would remove orphaned $path on $node ($((size_kb * 1024)) bytes)."
    else
      echo "Removed orphaned $path on $node ($((size_kb * 1024)) bytes)."
    fi
  done
  if [[ "$DRY_RUN" == 1 ]]; then
    echo "DRY_RUN: batch $batch_index on $node would remove ${#paths[@]} orphaned dir(s) ($((batch_kb * 1024)) bytes)."
    return 0
  fi
  echo "Batch $batch_index on $node removed ${#paths[@]} orphaned dir(s) ($((batch_kb * 1024)) bytes)."
  if ! disk=$(node_disk "$node"); then
    echo "WARNING: could not read $DISK_PATH usage on $node after batch $batch_index." >&2
    return 0
  fi
  read -r disk_pct _ <<<"$disk"
  echo "$DISK_PATH on $node is ${disk_pct}% used after batch $batch_index."
}

# Deletes orphaned dirs on one node in batches, bounded by the per-run batch cap and time budget.
cleanup_orphaned_dirs() {
  local node=$1 candidates path rel batch_index=0 batch_start failures=0
  local -a candidate_paths=() orphan_paths=() batch_paths=()
  if ! candidates=$(node_run "$node" "$NODE_COMMAND_TIMEOUT" "sudo find $(shell_quote "$HOSTPATH_ROOT") -mindepth 2 -maxdepth 2 -type d -name '*-runner-*-work' -mmin +$MIN_AGE_MINUTES"); then
    echo "Could not list runner work dirs on $node; skipping directory cleanup."
    return 1
  fi
  mapfile -t candidate_paths <<<"$candidates"
  for path in "${candidate_paths[@]}"; do
    [[ -n "$path" ]] || continue
    if ! is_cleanup_candidate "$path"; then
      echo "ERROR: refusing to touch '$path' on $node; it is not a runner work dir under $HOSTPATH_ROOT." >&2
      failures=1
      continue
    fi
    rel=${path#"$HOSTPATH_ROOT"/}
    if is_protected "$rel" "$path"; then
      continue
    fi
    orphan_paths+=("$path")
  done
  for ((batch_start = 0; batch_start < ${#orphan_paths[@]}; batch_start += CLEANUP_BATCH_SIZE)); do
    if (( cleanup_batches >= MAX_CLEANUP_BATCHES )); then
      echo "Batch cap of $MAX_CLEANUP_BATCHES reached; leaving remaining orphaned dirs on $node for the next run."
      break
    fi
    if (( $(date +%s) - run_started_at >= CLEANUP_TIME_BUDGET_SECONDS )); then
      echo "Time budget of ${CLEANUP_TIME_BUDGET_SECONDS}s reached; leaving remaining orphaned dirs on $node for the next run."
      break
    fi
    cleanup_batches=$((cleanup_batches + 1))
    batch_index=$((batch_index + 1))
    batch_paths=("${orphan_paths[@]:batch_start:CLEANUP_BATCH_SIZE}")
    if ! delete_batch "$node" "$batch_index" "${batch_paths[@]}"; then
      break
    fi
  done
  return "$failures"
}

# Prints "<percent used> <used KiB>" for DISK_PATH.
node_disk() {
  node_run "$1" "$NODE_COMMAND_TIMEOUT" "df -P $(shell_quote "$DISK_PATH") | awk 'NR == 2 { print int(\$5), \$3 }'"
}

prune_unused_images() {
  local node=$1 disk before_pct before_kb after_pct after_kb
  if ! disk=$(node_disk "$node"); then
    echo "Could not read disk usage on $node; skipping image prune." >&2
    return 1
  fi
  read -r before_pct before_kb <<<"$disk"
  if (( FORCE_IMAGE_PRUNE != 1 && before_pct <= IMAGE_PRUNE_THRESHOLD_PERCENT )); then
    return 0
  fi
  if [[ "$DRY_RUN" == 1 ]]; then
    echo "DRY_RUN: would prune unused images on $node (${before_pct}% used)."
    return 0
  fi
  if ! node_run "$node" "$NODE_DELETE_TIMEOUT" "sudo crictl rmi --prune"; then
    echo "ERROR: unused image prune failed on $node." >&2
    return 1
  fi
  if ! disk=$(node_disk "$node"); then
    echo "Could not read disk usage on $node after image prune." >&2
    return 1
  fi
  read -r after_pct after_kb <<<"$disk"
  echo "Pruned unused images on $node: ${before_pct}% -> ${after_pct}% used ($(((before_kb - after_kb) * 1024)) bytes freed)."
}

warn_if_over_high_water() {
  local node=$1 disk pct _
  if ! disk=$(node_disk "$node"); then
    echo "Could not read disk usage on $node for the high-water check." >&2
    return 1
  fi
  read -r pct _ <<<"$disk"
  if (( pct > DISK_HIGH_WATER_PERCENT )); then
    echo "WARNING: $DISK_PATH on $node is ${pct}% used, above the ${DISK_HIGH_WATER_PERCENT}% high-water mark."
  fi
}

failures=0
for node in $nodes; do
  if ! node_run "$node" 15s true >/dev/null 2>&1; then
    echo "Node $node unreachable, skipping."
    continue
  fi
  cleanup_orphaned_dirs "$node" || failures=1
  prune_unused_images "$node" || failures=1
  warn_if_over_high_water "$node" || failures=1
done

exit "$failures"
