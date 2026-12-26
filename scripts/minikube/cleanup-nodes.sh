#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)
DEFAULTS="${1:-$REPO_ROOT/runners/qtile/defaults.sh}"
# shellcheck source=/dev/null
source "$DEFAULTS"

mapfile -t RUNNER_NAMESPACES < <(
  awk -F'"' '/^namespaceOverride:/ { print $2 }' "$REPO_ROOT"/runners/*/values.runner-set.yaml | sort -u
)
if (( ${#RUNNER_NAMESPACES[@]} == 0 )); then
  echo "ERROR: could not determine runner namespaces from $REPO_ROOT/runners/*/values.runner-set.yaml." >&2
  exit 1
fi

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
cleanup_incomplete=0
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

# Protection is decided from cluster state, so an unreadable API or empty list means no deletions at all.
kube_list() {
  timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" get "$@" -o json 2>/dev/null
}
has_items() {
  [[ -n "$1" ]] && jq -e '(.items | type == "array") and (.items | length > 0)' <<<"$1" >/dev/null 2>&1
}
pv_json=""
pvc_json=""
pod_json=""
if ! pv_json=$(kube_list pv) || ! pvc_json=$(kube_list pvc -A) || ! pod_json=$(kube_list pods -A); then
  echo "Could not list PVs, PVCs, or pods for Minikube profile '$PROFILE'; skipping node cleanup."
  exit 0
fi
if ! has_items "$pv_json" || ! has_items "$pvc_json" || ! has_items "$pod_json"; then
  echo "PV, PVC, or pod list for Minikube profile '$PROFILE' is empty; skipping node cleanup."
  exit 0
fi
# Protect every non-Released PV, every Released Retain PV, every Bound/Pending (or unknown-phase) PVC, and every pod ref.
if ! pv_refs=$(jq -r '.items[] | select((.status.phase // "") != "Released" or .spec.persistentVolumeReclaimPolicy != "Delete") | (.spec.hostPath.path // empty), (if .spec.claimRef then "\(.spec.claimRef.namespace)/\(.spec.claimRef.name)" else empty end)' <<<"$pv_json") ||
  ! pvc_refs=$(jq -r '.items[] | select((.status.phase // "") == "" or .status.phase == "Bound" or .status.phase == "Pending") | "\(.metadata.namespace)/\(.metadata.name)"' <<<"$pvc_json") ||
  ! pod_refs=$(jq -r '.items[] as $pod | $pod.spec.volumes[]? | if .persistentVolumeClaim then "\($pod.metadata.namespace)/\(.persistentVolumeClaim.claimName)" elif .hostPath then .hostPath.path else empty end' <<<"$pod_json"); then
  echo "Could not parse PV, PVC, or pod data; cleanup failed." >&2
  exit 1
fi
protected_refs="$pv_refs"$'\n'"$pvc_refs"$'\n'"$pod_refs"

is_runner_namespace() {
  local ns=$1 allowed
  for allowed in "${RUNNER_NAMESPACES[@]}"; do
    [[ "$ns" == "$allowed" ]] && return 0
  done
  return 1
}

is_runner_work_name() {
  [[ "$1" == *-runner-*-work && "$1" != tool-cache-runnerset ]]
}

# Only unprotect and delete Released Delete PVs that are aged runner work claims and unreferenced.
min_age_cutoff=$(( $(date +%s) - MIN_AGE_MINUTES * 60 ))
released_delete_pvs=$(jq -r --argjson cutoff "$min_age_cutoff" '
  def parse_ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
  .items[]
  | select(.status.phase == "Released" and .spec.persistentVolumeReclaimPolicy == "Delete")
  | ((.status.lastPhaseTransitionTime // .metadata.creationTimestamp // "") as $ts
     | [
         .metadata.name,
         (.spec.claimRef.namespace // ""),
         (.spec.claimRef.name // ""),
         (.spec.hostPath.path // ""),
         (if $ts != "" and (($ts | parse_ts) <= $cutoff) then "old" else "fresh" end)
       ] | @tsv)
' <<<"$pv_json")
deletable_released_pvs=()
while IFS=$'\t' read -r pv_name pv_ns pv_claim pv_path pv_age; do
  [[ -n "$pv_name" ]] || continue
  pv_rel=""
  [[ -n "$pv_ns" && -n "$pv_claim" ]] && pv_rel="$pv_ns/$pv_claim"
  pv_base=""
  [[ -n "$pv_path" ]] && pv_base="${pv_path##*/}"
  if is_runner_namespace "$pv_ns" && is_runner_work_name "$pv_claim" &&
    { [[ -z "$pv_base" ]] || is_runner_work_name "$pv_base"; } &&
    [[ "$pv_age" == old ]] &&
    ! grep -Fqx -e "$pv_rel" -e "$pv_path" <<<"$protected_refs"; then
    deletable_released_pvs+=("${pv_name}"$'\t'"${pv_rel}")
  else
    [[ -n "$pv_path" ]] && protected_refs+=$'\n'"$pv_path"
    [[ -n "$pv_rel" ]] && protected_refs+=$'\n'"$pv_rel"
    echo "WARNING: Released PV $pv_name has reclaimPolicy Delete; leaving it and its hostPath data in place for manual review."
  fi
done <<<"$released_delete_pvs"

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
  is_runner_namespace "$namespace" || return 1
  is_runner_work_name "$name"
}

is_protected() {
  grep -Fqx -e "$1" -e "$2" <<<"$protected_refs"
}

# Refuses symlinks (work dir or parent namespace dir) and any resolved path outside HOSTPATH_ROOT.
check_batch_safe() {
  local node=$1 quoted_paths=$2 quoted_root
  quoted_root=$(shell_quote "$HOSTPATH_ROOT")
  node_run "$node" "$NODE_COMMAND_TIMEOUT" "sudo sh -c 'root_real=\$(readlink -f -- \"\$1\") || exit 2; shift; for p in \"\$@\"; do if [ -L \"\$p\" ] || [ -L \"\${p%/*}\" ]; then echo \"ERROR: refusing symlink \$p\" >&2; exit 2; fi; if [ ! -d \"\$p\" ]; then continue; fi; p_real=\$(readlink -f -- \"\$p\") || exit 2; case \"\$p_real\" in \"\$root_real\"/*/*) ;; *) echo \"ERROR: path escapes root \$p\" >&2; exit 2 ;; esac; done' _ $quoted_root $quoted_paths"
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
  if ! check_batch_safe "$node" "$quoted_paths"; then
    echo "WARNING: safety check failed for batch $batch_index on $node; stopping runner work dir cleanup on $node." >&2
    return 2
  fi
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
      cleanup_incomplete=1
      echo "Batch cap of $MAX_CLEANUP_BATCHES reached; leaving remaining orphaned dirs on $node for the next run."
      break
    fi
    if (( $(date +%s) - run_started_at >= CLEANUP_TIME_BUDGET_SECONDS )); then
      cleanup_incomplete=1
      echo "Time budget of ${CLEANUP_TIME_BUDGET_SECONDS}s reached; leaving remaining orphaned dirs on $node for the next run."
      break
    fi
    cleanup_batches=$((cleanup_batches + 1))
    batch_index=$((batch_index + 1))
    batch_paths=("${orphan_paths[@]:batch_start:CLEANUP_BATCH_SIZE}")
    batch_rc=0
    delete_batch "$node" "$batch_index" "${batch_paths[@]}" || batch_rc=$?
    if (( batch_rc != 0 )); then
      cleanup_incomplete=1
      (( batch_rc == 2 )) && failures=1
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
    cleanup_incomplete=1
    echo "Node $node unreachable, skipping."
    continue
  fi
  if ! cleanup_orphaned_dirs "$node"; then
    cleanup_incomplete=1
    failures=1
  fi
  prune_unused_images "$node" || failures=1
  warn_if_over_high_water "$node" || failures=1
done

delete_released_pvs() {
  local entry pv_name pv_rel
  (( ${#deletable_released_pvs[@]} > 0 )) || return 0
  if (( cleanup_incomplete != 0 )); then
    echo "Skipping deletion of ${#deletable_released_pvs[@]} Released PV(s) because node directory cleanup did not finish on every node."
    return 0
  fi
  for entry in "${deletable_released_pvs[@]}"; do
    IFS=$'\t' read -r pv_name pv_rel <<<"$entry"
    if [[ "$DRY_RUN" == 1 ]]; then
      echo "DRY_RUN: would delete Released PV $pv_name ($pv_rel)."
      continue
    fi
    if timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" delete pv "$pv_name" >/dev/null; then
      echo "Deleted Released PV $pv_name ($pv_rel)."
    else
      echo "WARNING: failed to delete Released PV $pv_name ($pv_rel)." >&2
      failures=1
    fi
  done
}
delete_released_pvs

exit "$failures"
