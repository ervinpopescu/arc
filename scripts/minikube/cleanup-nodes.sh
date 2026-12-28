#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)
# shellcheck source=/dev/null
source "${1:-$REPO_ROOT/runners/qtile/defaults.sh}"

export MINIKUBE_HOME="${MINIKUBE_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/minikube}"
PROFILE="${DEFAULT_MINIKUBE_PROFILE:-prod}"
DRY_RUN="${DRY_RUN:-0}"
LOCK_FILE="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/minikube-cleanup-${PROFILE}.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  if [[ "$DRY_RUN" == 1 ]]; then
    echo "ERROR: another cleanup run holds lock $LOCK_FILE; dry run aborted." >&2
    exit 1
  fi
  exit 0
fi

mapfile -t RUNNER_NAMESPACES < <(
  awk '/^namespaceOverride:[[:space:]]*/ {
    sub(/^namespaceOverride:[[:space:]]*/, ""); sub(/[[:space:]]*#.*$/, "")
    sub(/[[:space:]]+$/, ""); gsub(/^["'\'']|["'\'']$/, ""); if (length($0)) print
  }' "$REPO_ROOT"/runners/*/values.runner-set.yaml | sort -u
)
(( ${#RUNNER_NAMESPACES[@]} > 0 )) || { echo "ERROR: no runner namespaces found in values.runner-set.yaml." >&2; exit 1; }
declare -A RUNNER_NS_SET=()
for ns in "${RUNNER_NAMESPACES[@]}"; do
  [[ "$ns" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || { echo "ERROR: invalid runner namespace '$ns'." >&2; exit 1; }
  RUNNER_NS_SET[$ns]=1
done

# ARC controller (controllers/actions.github.com/resourcebuilder.go) sets
# EphemeralRunnerSet GenerateName="<ars>-" and EphemeralRunner
# GenerateName="<ers>-runner-". Kubernetes SimpleNameGenerator appends 5 random
# [a-z0-9] chars to each, the pod takes the runner name, and the generic
# ephemeral volume controller names the PVC "<pod>-work". All live runner work
# PVs match this pattern. Collisions are rare but still possible; refreshing
# cluster refs before each batch and re-checking inode and age before removal
# protect against reuse.
RUNNER_WORK_NAME_RE='^[a-z0-9][a-z0-9-]*-[a-z0-9]{5}-runner-[a-z0-9]{5}-work$'

HOSTPATH_ROOT="${HOSTPATH_ROOT:-/mnt/vda1/hostpath-provisioner}"
DISK_PATH="${DISK_PATH:-/mnt/vda1}"
MIN_AGE_MINUTES="${MIN_AGE_MINUTES:-1440}"
IMAGE_PRUNE_THRESHOLD_PERCENT="${IMAGE_PRUNE_THRESHOLD_PERCENT:-60}"
DISK_HIGH_WATER_PERCENT="${DISK_HIGH_WATER_PERCENT:-90}"
FORCE_IMAGE_PRUNE="${FORCE_IMAGE_PRUNE:-0}"
MINIKUBE_COMMAND_TIMEOUT="${MINIKUBE_COMMAND_TIMEOUT:-30s}"
KUBECTL_COMMAND_TIMEOUT="${KUBECTL_COMMAND_TIMEOUT:-30s}"
NODE_COMMAND_TIMEOUT="${NODE_COMMAND_TIMEOUT:-30s}"
NODE_DELETE_TIMEOUT="${NODE_DELETE_TIMEOUT:-15m}"
PV_DELETE_WAIT_SECONDS="${PV_DELETE_WAIT_SECONDS:-30}"
CLEANUP_BATCH_SIZE="${CLEANUP_BATCH_SIZE:-25}"
MAX_CLEANUP_BATCHES="${MAX_CLEANUP_BATCHES:-20}"
CLEANUP_TIME_BUDGET_SECONDS="${CLEANUP_TIME_BUDGET_SECONDS:-1800}"
STATUS_ATTEMPTS="${STATUS_ATTEMPTS:-4}"
STATUS_RETRY_DELAY_SECONDS="${STATUS_RETRY_DELAY_SECONDS:-15}"

if [[ ! "$HOSTPATH_ROOT" =~ ^/[A-Za-z0-9._/-]+$ || "$HOSTPATH_ROOT" =~ (^|/)\.\.?(/|$) ||
  ! "$DISK_PATH" =~ ^/[A-Za-z0-9._/-]+$ || "$DISK_PATH" =~ (^|/)\.\.?(/|$) ||
  ! "$MIN_AGE_MINUTES" =~ ^[0-9]+$ || ! "$IMAGE_PRUNE_THRESHOLD_PERCENT" =~ ^[0-9]+$ ||
  ! "$DISK_HIGH_WATER_PERCENT" =~ ^[0-9]+$ || ! "$PV_DELETE_WAIT_SECONDS" =~ ^[0-9]+$ ||
  ! "$CLEANUP_BATCH_SIZE" =~ ^[1-9][0-9]*$ || ! "$MAX_CLEANUP_BATCHES" =~ ^[1-9][0-9]*$ ||
  ! "$CLEANUP_TIME_BUDGET_SECONDS" =~ ^[1-9][0-9]*$ ||
  ! "$STATUS_ATTEMPTS" =~ ^[1-9][0-9]*$ || ! "$STATUS_RETRY_DELAY_SECONDS" =~ ^[0-9]+$ ]]; then
  echo "ERROR: invalid cleanup configuration." >&2
  exit 1
fi
clean_root=$(jq -rn --arg p "$HOSTPATH_ROOT" '$p | gsub("/+"; "/") | sub("/+$"; "") | if . == "" then "/" else . end')
run_started_at=$(date +%s)
cutoff_epoch=$(( run_started_at - MIN_AGE_MINUTES * 60 ))
refs_refreshed_at=0
cleanup_batches=0
[[ "$DRY_RUN" == 1 ]] && echo "DRY_RUN=1: reporting only; nothing will be removed or pruned."

kube_list() { timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" get "$@" -o json 2>/dev/null; }
check_complete() {
  jq -e '(.metadata.continue // "") == ""' <<<"$2" >/dev/null 2>&1 || {
    echo "ERROR: incomplete API list for $1 (continue token present); aborting before any delete." >&2
    exit 1
  }
}
has_items() { [[ -n "$1" ]] && jq -e '(.items | type == "array") and (.items | length > 0)' <<<"$1" >/dev/null 2>&1; }

status_output="" status_result=0 nodes_json=""
for (( attempt = 1; attempt <= STATUS_ATTEMPTS; attempt++ )); do
  if status_output=$(timeout "$MINIKUBE_COMMAND_TIMEOUT" minikube status -p "$PROFILE" 2>/dev/null); then
    status_result=0; break
  else
    status_result=$?
  fi
  (( attempt == STATUS_ATTEMPTS )) || sleep "$STATUS_RETRY_DELAY_SECONDS"
done
if (( status_result == 0 )); then
  grep -q 'host: Running' <<<"$status_output" || { echo "Minikube profile '$PROFILE' is not running; skipping node cleanup."; exit 0; }
else
  if nodes_json=$(kube_list nodes); then
    check_complete nodes "$nodes_json"
    if jq -e '(.items | length > 0) and all(.items[]; any(.status.conditions[]?; .type == "Ready" and .status == "True"))' <<<"$nodes_json" >/dev/null 2>&1; then
      echo "Minikube status for '$PROFILE' failed (exit $status_result) but every node is Ready; continuing with cleanup."
    else
      echo "Could not determine Minikube profile '$PROFILE' status (exit $status_result) and nodes are not all Ready; skipping node cleanup."; exit 0
    fi
  else
    echo "Could not determine Minikube profile '$PROFILE' status (exit $status_result) and nodes are not all Ready; skipping node cleanup."; exit 0
  fi
fi

# shellcheck disable=SC2016
jq_clean='
  def clean_path:
    gsub("/+"; "/") | split("/")
    | reduce .[] as $s ([]; if $s == "" or $s == "." then . elif $s == ".." then (if length > 0 then .[:-1] else . end) else . + [$s] end)
    | "/" + join("/");
'
declare -A protected_claims=()
global_hostpaths=()
declare -A node_hostpaths=()
declare -A released_pv_by_rel=()
runner_ns_json=$(printf '%s\n' "${RUNNER_NAMESPACES[@]}" | jq -R . | jq -s .)

add_protected_claim() { if [[ -n "$1" && "$1" != "-" ]]; then protected_claims[$1]=1; fi; }
add_global_hostpath() { if [[ -n "$1" && "$1" != "-" ]]; then global_hostpaths+=("$1"); fi; }
add_node_hostpath() {
  local node=$1 hp=$2
  if [[ -n "$hp" && "$hp" != "-" ]]; then
    if [[ -z "$node" || "$node" == "-" ]]; then global_hostpaths+=("$hp")
    else node_hostpaths[$node]+="${hp}"$'\n'; fi
  fi
}

hp_overlaps() {
  local rel=$1 hp=$2 cand
  [[ "$hp" == "/" ]] && return 0
  for cand in "$clean_root/$rel" "/mnt/vda1/hostpath-provisioner/$rel" "/tmp/hostpath-provisioner/$rel"; do
    [[ "$cand" == "$hp" || "$cand" == "$hp"/* || "$hp" == "$cand"/* ]] && return 0
  done
  return 1
}

is_protected() {
  local node=$1 rel="$2/$3" hp n
  [[ -n "${protected_claims[$rel]:-}" ]] && return 0
  for hp in "${global_hostpaths[@]}"; do
    hp_overlaps "$rel" "$hp" && return 0
  done
  if [[ -n "$node" ]]; then
    while IFS= read -r hp; do
      [[ -n "$hp" ]] && hp_overlaps "$rel" "$hp" && return 0
    done <<<"${node_hostpaths[$node]:-}"
  else
    for n in "${!node_hostpaths[@]}"; do
      while IFS= read -r hp; do
        [[ -n "$hp" ]] && hp_overlaps "$rel" "$hp" && return 0
      done <<<"${node_hostpaths[$n]:-}"
    done
  fi
  return 1
}

load_cluster_refs() {
  local mode=$1 pv_json pvc_json pod_json claim_out pv_hp_out pod_hp_out released_pvs_tsv
  local line hp_node hp_path verdict pv_name pv_uid pv_rv f5 f6 pv_chp pv_rel
  if [[ "$mode" == initial && -z "$nodes_json" ]] && ! nodes_json=$(kube_list nodes); then
    echo "Could not list PVs, PVCs, or pods for Minikube profile '$PROFILE'; skipping node cleanup."; exit 0
  fi
  if ! pv_json=$(kube_list pv) || ! pvc_json=$(kube_list pvc -A) || ! pod_json=$(kube_list pods -A); then
    if [[ "$mode" == initial ]]; then
      echo "Could not list PVs, PVCs, or pods for Minikube profile '$PROFILE'; skipping node cleanup."; exit 0
    fi
    return 1
  fi
  [[ "$mode" == initial ]] && check_complete nodes "$nodes_json"
  check_complete pv "$pv_json"
  check_complete pvc "$pvc_json"
  check_complete pods "$pod_json"
  if ! has_items "$pv_json" || ! has_items "$pvc_json" || ! has_items "$pod_json" ||
    { [[ "$mode" == initial ]] && ! has_items "$nodes_json"; }; then
    if [[ "$mode" == initial ]]; then
      echo "PV, PVC, or pod list for Minikube profile '$PROFILE' is empty; skipping node cleanup."; exit 0
    fi
    return 1
  fi

  # Protect non-Released PVs, Retain PVs, all existing PVCs (any phase), pod names, and pod volumes.
  # Compare pod hostPaths only against pods on the same node, and exempt only the verified
  # minikube storage-provisioner pod's /tmp hostPath mount.
  if ! claim_out=$(jq -rs '
      (.[0].items[] | select((.status.phase // "") != "Released" or .spec.persistentVolumeReclaimPolicy != "Delete")
        | select((.spec.claimRef.namespace // "") != "" and (.spec.claimRef.name // "") != "")
        | "\(.spec.claimRef.namespace)/\(.spec.claimRef.name)"),
      (.[1].items[] | "\(.metadata.namespace)/\(.metadata.name)"),
      (.[2].items[] as $p | "\($p.metadata.namespace)/\($p.metadata.name)-work",
        ($p.spec.volumes[]? | if .persistentVolumeClaim then "\($p.metadata.namespace)/\(.persistentVolumeClaim.claimName)"
          elif .ephemeral then "\($p.metadata.namespace)/\($p.metadata.name)-\(.name)" else empty end))
    ' <<<"$pv_json"$'\n'"$pvc_json"$'\n'"$pod_json") ||
    ! pv_hp_out=$(jq -r "$jq_clean"'
      .items[] | select((.status.phase // "") != "Released" or .spec.persistentVolumeReclaimPolicy != "Delete")
      | (.spec.hostPath.path // empty) | select(startswith("/")) | clean_path
    ' <<<"$pv_json") ||
    ! pod_hp_out=$(jq -r "$jq_clean"'
      def is_provisioner_tmp($p; $hp):
        $p.metadata.namespace == "kube-system"
        and $p.metadata.name == "storage-provisioner"
        and ($p.spec.serviceAccountName // "") == "storage-provisioner"
        and (($p.spec.containers // []) | length == 1)
        and ($p.spec.containers[0].image // "") == "gcr.io/k8s-minikube/storage-provisioner:v5"
        and $hp == "/tmp";
      .items[] as $p | ($p.spec.nodeName // "-") as $node
      | $p.spec.volumes[]? | (.hostPath.path // empty) | select(startswith("/")) | clean_path as $hp
      | select(is_provisioner_tmp($p; $hp) | not)
      | "\($node)\t\($hp)"
    ' <<<"$pod_json"); then
    echo "ERROR: could not parse PV, PVC, or pod data; aborting." >&2
    exit 1
  fi
  protected_claims=()
  global_hostpaths=()
  node_hostpaths=()
  while IFS= read -r line; do add_protected_claim "$line"; done <<<"$claim_out"
  while IFS= read -r line; do add_global_hostpath "$line"; done <<<"$pv_hp_out"
  while IFS=$'\t' read -r hp_node hp_path; do add_node_hostpath "$hp_node" "$hp_path"; done <<<"$pod_hp_out"

  # Only Released Delete minikube-hostpath (never CSI) PVs for strict runner work claims
  # aged >= MIN_AGE_MINUTES from status.lastPhaseTransitionTime are candidates.
  # /mnt/vda1/hostpath-provisioner and /tmp/hostpath-provisioner are verified on each node
  # in scan_node to point to the same directory when HOSTPATH_ROOT is one of them.
  # shellcheck disable=SC2016
  if ! released_pvs_tsv=$(jq -r --arg root "$clean_root" --arg work_re "$RUNNER_WORK_NAME_RE" \
    --argjson cutoff "$cutoff_epoch" --argjson ns_list "$runner_ns_json" "$jq_clean"'
    def parse_ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    .items[] | select(.status.phase == "Released" and .spec.persistentVolumeReclaimPolicy == "Delete")
    | (.metadata.name // "") as $name | (.metadata.uid // "") as $uid | (.metadata.resourceVersion // "") as $rv
    | (.spec.claimRef.namespace // "") as $ns | (.spec.claimRef.name // "") as $claim
    | (if $ns != "" and $claim != "" then "\($ns)/\($claim)" else "-" end) as $rel
    | (.spec.hostPath.path // "") as $hp
    | (if ($hp | startswith("/")) then ($hp | clean_path) else "-" end) as $chp
    | (.status.lastPhaseTransitionTime // "") as $ts
    | ((try ($ts | parse_ts) catch null) as $t | $ts != "" and $t != null and $t <= $cutoff) as $aged
    | ($hp != "" and ($hp | test("(^|/)\\.\\.(/|$)") | not) and
        ($chp == "\($root)/\($rel)" or $chp == "/mnt/vda1/hostpath-provisioner/\($rel)" or $chp == "/tmp/hostpath-provisioner/\($rel)")) as $hp_ok
    | if ($name | test("^[a-z0-9][a-z0-9.-]*$")) and $uid != "" and $rv != "" and
        (.metadata.annotations["pv.kubernetes.io/provisioned-by"] // "") == "k8s.io/minikube-hostpath" and
        .spec.csi == null and ($ns_list | index($ns)) != null and ($claim | test($work_re)) and $hp_ok and $aged
      then ["OK", $name, $uid, $rv, $ns, $claim, $chp] else ["KEEP", $name, "-", "-", $rel, "-", $chp] end
    | @tsv
  ' <<<"$pv_json"); then
    echo "ERROR: could not parse Released PV data; aborting." >&2
    exit 1
  fi

  [[ "$mode" == initial ]] && released_pv_by_rel=()
  while IFS=$'\t' read -r verdict pv_name pv_uid pv_rv f5 f6 pv_chp; do
    [[ -n "$verdict" ]] || continue
    if [[ "$verdict" == "OK" ]] && ! is_protected "" "$f5" "$f6"; then
      if [[ "$mode" == initial ]]; then
        pv_rel="$f5/$f6"
        if [[ -n "${released_pv_by_rel[$pv_rel]:-}" ]]; then
          unset "released_pv_by_rel[$pv_rel]"
          add_protected_claim "$pv_rel"; add_global_hostpath "$pv_chp"
          echo "WARNING: multiple Released PVs reference $pv_rel; leaving them and their hostPath data in place for manual review."
        else
          released_pv_by_rel[$pv_rel]="${pv_name}"$'\t'"${pv_uid}"$'\t'"${pv_rv}"
        fi
      fi
    else
      [[ "$verdict" == "OK" ]] && pv_rel="$f5/$f6" || pv_rel="$f5"
      add_protected_claim "$pv_rel"; add_global_hostpath "$pv_chp"
      [[ "$mode" == initial ]] && echo "WARNING: Released PV $pv_name has reclaimPolicy Delete; leaving it and its hostPath data in place for manual review."
    fi
  done <<<"$released_pvs_tsv"
  refs_refreshed_at=$(date +%s)
}

load_cluster_refs initial

if ! nodes=$(timeout "$MINIKUBE_COMMAND_TIMEOUT" minikube node list -p "$PROFILE" 2>/dev/null | awk 'NF { print $1 }') || [[ -z "$nodes" ]]; then
  echo "ERROR: could not list nodes for Minikube profile '$PROFILE'; aborting." >&2; exit 1
fi
declare -A minikube_node_set=()
for node in $nodes; do minikube_node_set[$node]=1; done
mapfile -t kube_nodes < <(jq -r '.items[].metadata.name // empty' <<<"$nodes_json")
for knode in "${kube_nodes[@]}"; do
  [[ -n "${minikube_node_set[$knode]:-}" ]] || {
    echo "ERROR: minikube node list is missing Kubernetes node '$knode'; aborting before any delete." >&2; exit 1
  }
done

shell_quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
node_run() { timeout "$2" minikube ssh -p "$PROFILE" -n "$1" -- "$3" </dev/null | tr -d '\r'; }

# Scan every reachable node before deleting any PV or folder.
reachable_nodes=() any_node_unreachable=0
declare -A recent_dirs=() node_ns_old_entries=()

scan_node() {
  local node=$1 ns quoted_root quoted_ns=() scan_out age dir_ns dir_name dir_ino
  quoted_root=$(shell_quote "$HOSTPATH_ROOT")
  for ns in "${RUNNER_NAMESPACES[@]}"; do quoted_ns+=("$(shell_quote "$ns")"); done
  # shellcheck disable=SC2016
  local remote_scan='set -eu; root=$1; cutoff=$2; shift 2; if [ "$root" = /mnt/vda1/hostpath-provisioner ] || [ "$root" = /tmp/hostpath-provisioner ]; then a=$(stat -Lc "%d:%i" /mnt/vda1/hostpath-provisioner 2>/dev/null || true); b=$(stat -Lc "%d:%i" /tmp/hostpath-provisioner 2>/dev/null || true); [ -n "$a" ] && [ -n "$b" ] && [ "$a" = "$b" ] || { echo "ERROR: /mnt/vda1/hostpath-provisioner and /tmp/hostpath-provisioner differ" >&2; exit 2; }; fi; [ ! -L "$root" ] || { echo "ERROR: refusing symlink $root" >&2; exit 2; }; [ -d "$root" ] || exit 0; root_real=$(cd -P -- "$root" && pwd -P) || exit 2; cd -P -- "$root_real" || exit 2; for ns in "$@"; do [ ! -L "$ns" ] || { echo "ERROR: refusing symlink $root_real/$ns" >&2; exit 2; }; [ -d "$ns" ] || continue; ( cd -P -- "$ns" || exit 2; [ "$(pwd -P)" = "$root_real/$ns" ] || { echo "ERROR: namespace path escapes root ($ns)" >&2; exit 2; }; find . -mindepth 1 -maxdepth 1 -type d -name "*-runner-*-work" -exec sh -c '\''LC_ALL=C; ns=$1; cutoff=$2; shift 2; for p in "$@"; do n=${p#./}; case "$n" in *[!a-z0-9-]*) continue ;; esac; st=$(stat -c "%i %Y" -- "$p" 2>/dev/null) || continue; ino=${st%% *}; mtime=${st#* }; if [ "$mtime" -le "$cutoff" ]; then age=old; else age=recent; fi; printf "%s\t%s\t%s\t%s\n" "$age" "$ns" "$n" "$ino"; done'\'' _ "$ns" "$cutoff" {} + ); done'
  if ! scan_out=$(node_run "$node" "$NODE_COMMAND_TIMEOUT" "sudo sh -c $(shell_quote "$remote_scan") _ $quoted_root $cutoff_epoch ${quoted_ns[*]}"); then
    echo "ERROR: could not scan runner work dirs on $node; aborting before any delete." >&2; exit 1
  fi
  while IFS=$'\t' read -r age dir_ns dir_name dir_ino; do
    [[ -n "$age" ]] || continue
    if [[ ( "$age" != "old" && "$age" != "recent" ) || -z "${RUNNER_NS_SET[$dir_ns]:-}" || ! "$dir_ino" =~ ^[0-9]+$ ]]; then
      echo "ERROR: refusing unexpected scan entry '$age/$dir_ns/$dir_name/$dir_ino' on $node; aborting before any delete." >&2; exit 1
    fi
    [[ "$dir_name" =~ $RUNNER_WORK_NAME_RE ]] || continue
    if [[ "$age" == "recent" ]]; then recent_dirs["$dir_ns/$dir_name"]=1
    else node_ns_old_entries["$node/$dir_ns"]+="${dir_name}:${dir_ino}"$'\n'; fi
  done <<<"$scan_out"
}

for node in $nodes; do
  if ! node_run "$node" 15s true >/dev/null 2>&1; then
    any_node_unreachable=1; echo "Node $node unreachable, skipping."; continue
  fi
  reachable_nodes+=("$node"); scan_node "$node"
done

failures=0
declare -A approved_pv_rels=()

wait_pv_gone() {
  local pv_name=$1 deadline=$(( $(date +%s) + PV_DELETE_WAIT_SECONDS )) out
  while :; do
    if out=$(timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" get pv "$pv_name" --ignore-not-found -o name 2>/dev/null); then
      [[ -z "$out" ]] && return 0
    fi
    (( $(date +%s) >= deadline )) && return 1
    sleep 1
  done
}

# Delete qualifying Released PV objects FIRST with atomic uid + resourceVersion preconditions,
# and wait until each PV object is actually gone (finalizer cleared) before approving folder removal.
if (( ${#released_pv_by_rel[@]} > 0 )); then
  if (( any_node_unreachable != 0 )); then
    echo "Skipping deletion of ${#released_pv_by_rel[@]} Released PV(s) because not all nodes were reachable."
  else
    mapfile -t sorted_pv_rels < <(printf '%s\n' "${!released_pv_by_rel[@]}" | sort)
    for rel in "${sorted_pv_rels[@]}"; do
      IFS=$'\t' read -r pv_name pv_uid pv_rv <<<"${released_pv_by_rel[$rel]}"
      if [[ -n "${recent_dirs[$rel]:-}" ]]; then
        echo "WARNING: Released PV $pv_name ($rel) has a recently modified folder; leaving it and its hostPath data in place."
        continue
      fi
      if [[ "$DRY_RUN" == 1 ]]; then
        echo "DRY_RUN: would delete Released PV $pv_name ($rel)."
        approved_pv_rels[$rel]=1; continue
      fi
      delete_opts=$(jq -cn --arg uid "$pv_uid" --arg rv "$pv_rv" \
        '{apiVersion:"v1",kind:"DeleteOptions",preconditions:{uid:$uid,resourceVersion:$rv}}')
      if ! timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" \
        delete --raw "/api/v1/persistentvolumes/$pv_name" -f - <<<"$delete_opts" >/dev/null; then
        echo "WARNING: could not delete Released PV $pv_name ($rel) with uid=$pv_uid resourceVersion=$pv_rv; leaving its folder in place." >&2
        failures=1; continue
      fi
      if ! wait_pv_gone "$pv_name"; then
        echo "WARNING: Released PV $pv_name ($rel) is still present after DELETE (finalizer pending); leaving its folder in place." >&2
        failures=1; continue
      fi
      echo "Deleted Released PV $pv_name ($rel)."
      approved_pv_rels[$rel]=1
    done
  fi
fi

node_disk() { node_run "$1" "$NODE_COMMAND_TIMEOUT" "df -P $(shell_quote "$DISK_PATH") | awk 'NR == 2 { print int(\$5), \$3 }'"; }

# Enters HOSTPATH_ROOT/<ns> without following links, re-checks inode and age, and removes checked names relative to it.
delete_batch() {
  local node=$1 ns=$2 batch_index=$3 spec name size_kb batch_kb=0 du_output disk disk_pct _ rc=0
  local -a specs=("${@:4}") quoted_specs=()
  local -A size_kb_by_name=()
  for spec in "${specs[@]}"; do quoted_specs+=("$(shell_quote "$spec")"); done
  # shellcheck disable=SC2016
  local remote_body='set -eu; root=$1; ns=$2; cutoff=$3; shift 3; [ ! -L "$root" ] || { echo "ERROR: refusing symlink $root" >&2; exit 2; }; root_real=$(cd -P -- "$root" && pwd -P) || exit 2; cd -P -- "$root_real" || exit 2; [ ! -L "$ns" ] || { echo "ERROR: refusing symlink $root_real/$ns" >&2; exit 2; }; [ -d "$ns" ] || exit 0; cd -P -- "$ns" || exit 2; [ "$(pwd -P)" = "$root_real/$ns" ] || { echo "ERROR: namespace path escapes root ($ns)" >&2; exit 2; }; for s in "$@"; do n=${s%%:*}; want_ino=${s#*:}; [ ! -L "$n" ] || { echo "ERROR: refusing symlink $root_real/$ns/$n" >&2; exit 2; }; [ -e "$n" ] || continue; [ -d "$n" ] || { echo "ERROR: refusing non-directory $root_real/$ns/$n" >&2; exit 2; }; st=$(stat -c "%i %Y" -- "$n" 2>/dev/null) || { echo "ERROR: stat failed for $root_real/$ns/$n" >&2; exit 2; }; got_ino=${st%% *}; got_mtime=${st#* }; [ "$got_ino" = "$want_ino" ] || { echo "ERROR: inode changed for $root_real/$ns/$n ($got_ino != $want_ino)" >&2; exit 2; }; [ "$got_mtime" -le "$cutoff" ] || { echo "ERROR: folder too recent for $root_real/$ns/$n" >&2; exit 2; }; done; for s in "$@"; do n=${s%%:*}; [ -d "$n" ] || continue; du -sk -- "./$n" 2>/dev/null || true; done'
  if [[ "$DRY_RUN" != 1 ]]; then
    # shellcheck disable=SC2016
    remote_body="$remote_body; for s in \"\$@\"; do n=\${s%%:*}; want_ino=\${s#*:}; [ ! -L \"\$n\" ] || { echo \"ERROR: refusing symlink \$root_real/\$ns/\$n\" >&2; exit 2; }; [ -d \"\$n\" ] || continue; st=\$(stat -c \"%i %Y\" -- \"\$n\" 2>/dev/null) || { echo \"ERROR: stat failed for \$root_real/\$ns/\$n\" >&2; exit 2; }; got_ino=\${st%% *}; got_mtime=\${st#* }; [ \"\$got_ino\" = \"\$want_ino\" ] || { echo \"ERROR: inode changed for \$root_real/\$ns/\$n (\$got_ino != \$want_ino)\" >&2; exit 2; }; [ \"\$got_mtime\" -le \"\$cutoff\" ] || { echo \"ERROR: folder too recent for \$root_real/\$ns/\$n\" >&2; exit 2; }; ionice -c 3 nice -n 19 rm -rf --one-file-system -- \"./\$n\" || exit 1; done"
  fi
  du_output=$(node_run "$node" "$NODE_DELETE_TIMEOUT" "sudo sh -c $(shell_quote "$remote_body") _ $(shell_quote "$HOSTPATH_ROOT") $(shell_quote "$ns") $cutoff_epoch ${quoted_specs[*]}") || rc=$?
  if (( rc == 2 )); then
    echo "WARNING: safety check failed for batch $batch_index on $node; stopping runner work dir cleanup on $node." >&2; return 2
  elif (( rc != 0 )); then
    echo "WARNING: batch $batch_index on $node failed; stopping runner work dir cleanup on $node." >&2; return 1
  fi
  while IFS=$'\t' read -r size_kb name; do size_kb_by_name[${name#./}]=$size_kb; done <<<"$du_output"
  for spec in "${specs[@]}"; do
    name=${spec%%:*}
    size_kb=${size_kb_by_name[$name]:-0}
    batch_kb=$((batch_kb + size_kb))
    if [[ "$DRY_RUN" == 1 ]]; then
      echo "DRY_RUN: would remove orphaned $HOSTPATH_ROOT/$ns/$name on $node ($((size_kb * 1024)) bytes)."
    else
      echo "Removed orphaned $HOSTPATH_ROOT/$ns/$name on $node ($((size_kb * 1024)) bytes)."
    fi
  done
  if [[ "$DRY_RUN" == 1 ]]; then
    echo "DRY_RUN: batch $batch_index on $node would remove ${#specs[@]} orphaned dir(s) ($((batch_kb * 1024)) bytes)."
    return 0
  fi
  echo "Batch $batch_index on $node removed ${#specs[@]} orphaned dir(s) ($((batch_kb * 1024)) bytes)."
  if disk=$(node_disk "$node"); then
    read -r disk_pct _ <<<"$disk"
    echo "$DISK_PATH on $node is ${disk_pct}% used after batch $batch_index."
  else
    echo "WARNING: could not read $DISK_PATH usage on $node after batch $batch_index." >&2
  fi
}

cleanup_node_dirs() {
  local node=$1 ns entry name rel batch_index=0 batch_start batch_rc node_stop=0
  local -a candidates=() orphan_entries=() batch_entries=() filtered_batch=()
  for ns in "${RUNNER_NAMESPACES[@]}"; do
    [[ -n "${node_ns_old_entries[$node/$ns]:-}" ]] || continue
    mapfile -t candidates <<<"${node_ns_old_entries[$node/$ns]}"
    orphan_entries=()
    for entry in "${candidates[@]}"; do
      [[ -n "$entry" ]] || continue
      name=${entry%%:*}
      rel="$ns/$name"
      is_protected "$node" "$ns" "$name" && continue
      [[ -n "${released_pv_by_rel[$rel]:-}" && -z "${approved_pv_rels[$rel]:-}" ]] && continue
      orphan_entries+=("$entry")
    done
    for ((batch_start = 0; batch_start < ${#orphan_entries[@]}; batch_start += CLEANUP_BATCH_SIZE)); do
      if (( cleanup_batches >= MAX_CLEANUP_BATCHES )); then
        echo "Batch cap of $MAX_CLEANUP_BATCHES reached; leaving remaining orphaned dirs on $node for the next run."
        node_stop=1; break
      fi
      if (( $(date +%s) - run_started_at >= CLEANUP_TIME_BUDGET_SECONDS )); then
        echo "Time budget of ${CLEANUP_TIME_BUDGET_SECONDS}s reached; leaving remaining orphaned dirs on $node for the next run."
        node_stop=1; break
      fi
      if (( $(date +%s) - refs_refreshed_at > 60 )); then
        if ! load_cluster_refs refresh; then
          echo "ERROR: could not refresh PV, PVC, or pod data before batch $((batch_index + 1)) on $node; stopping cleanup." >&2
          failures=1; node_stop=1; break
        fi
      fi
      filtered_batch=()
      for entry in "${orphan_entries[@]:batch_start:CLEANUP_BATCH_SIZE}"; do
        name=${entry%%:*}
        is_protected "$node" "$ns" "$name" && continue
        filtered_batch+=("$entry")
      done
      (( ${#filtered_batch[@]} > 0 )) || continue
      batch_entries=("${filtered_batch[@]}")
      cleanup_batches=$((cleanup_batches + 1))
      batch_index=$((batch_index + 1))
      batch_rc=0
      delete_batch "$node" "$ns" "$batch_index" "${batch_entries[@]}" || batch_rc=$?
      if (( batch_rc != 0 )); then
        (( batch_rc == 2 )) && failures=1
        node_stop=1; break
      fi
    done
    (( node_stop == 0 )) || break
  done
}

check_node_disk() {
  local node=$1 disk before_pct before_kb after_pct after_kb
  if ! disk=$(node_disk "$node"); then
    echo "Could not read disk usage on $node; skipping image prune." >&2; return 1
  fi
  read -r before_pct before_kb <<<"$disk"
  after_pct=$before_pct
  if (( FORCE_IMAGE_PRUNE == 1 || before_pct > IMAGE_PRUNE_THRESHOLD_PERCENT )); then
    if [[ "$DRY_RUN" == 1 ]]; then
      echo "DRY_RUN: would prune unused images on $node (${before_pct}% used)."
    elif ! node_run "$node" "$NODE_DELETE_TIMEOUT" "sudo crictl rmi --prune"; then
      echo "ERROR: unused image prune failed on $node." >&2; return 1
    elif ! disk=$(node_disk "$node"); then
      echo "Could not read disk usage on $node after image prune." >&2; return 1
    else
      read -r after_pct after_kb <<<"$disk"
      echo "Pruned unused images on $node: ${before_pct}% -> ${after_pct}% used ($(((before_kb - after_kb) * 1024)) bytes freed)."
    fi
  fi
  if (( after_pct > DISK_HIGH_WATER_PERCENT )); then
    echo "WARNING: $DISK_PATH on $node is ${after_pct}% used, above the ${DISK_HIGH_WATER_PERCENT}% high-water mark."
  fi
}

for node in "${reachable_nodes[@]}"; do
  cleanup_node_dirs "$node"
  check_node_disk "$node" || failures=1
done

exit "$failures"
