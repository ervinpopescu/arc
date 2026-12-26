#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
mkdir -p "$tmpdir/bin" "$tmpdir/runtime" "$tmpdir/fixtures"
unset DEFAULT_MINIKUBE_PROFILE DRY_RUN FORCE_IMAGE_PRUNE MIN_AGE_MINUTES FAKE_FIND_OUTPUT PRUNED_USAGE
unset CLEANUP_BATCH_SIZE MAX_CLEANUP_BATCHES CLEANUP_TIME_BUDGET_SECONDS FAKE_RM_DELAY FAKE_RM_FAIL
unset STATUS_ATTEMPTS STATUS_RETRY_DELAY_SECONDS FAKE_STATUS_FAILURES FAKE_NODES_FAIL FAKE_NODE_NOT_READY
export STATUS_RETRY_DELAY_SECONDS=0
export XDG_RUNTIME_DIR="$tmpdir/runtime"
export CLEANUP_LOG="$tmpdir/log"
export FIXTURES="$tmpdir/fixtures"
export HOSTPATH_ROOT="$tmpdir/hostpath"
export DISK_PATH="$tmpdir/disk"
export DISK_USAGE_FILE="$tmpdir/disk-usage"
export SCENARIO=healthy
export PATH="$tmpdir/bin:$PATH"
printf '' > "$CLEANUP_LOG"

# The fake node filesystem lives on prod-m02 only; prod sees no candidates so each orphan is handled once.
cat > "$tmpdir/bin/minikube" <<'MOCK'
#!/bin/bash
set -euo pipefail
printf 'minikube-home:%s\n' "${MINIKUBE_HOME:-unset}" >> "$CLEANUP_LOG"
# ssh calls are logged once, with their remote command, below.
[[ "$1" == ssh ]] || printf 'minikube:%s\n' "$*" >> "$CLEANUP_LOG"

remote_output() {
  local node=$1 remote_command=$2
  if [[ "$remote_command" == true ]]; then
    return 0
  fi
  if [[ "$remote_command" == "sudo find "* ]]; then
    if [[ "$node" != prod-m02 ]]; then
      return 0
    fi
    if [[ -n "${FAKE_FIND_OUTPUT:-}" ]]; then
      printf '%b' "$FAKE_FIND_OUTPUT"
      return 0
    fi
  fi
  if [[ "$remote_command" == *"rm -rf"* ]]; then
    if [[ -n "${FAKE_RM_DELAY:-}" ]]; then
      sleep "$FAKE_RM_DELAY"
    fi
    if [[ -n "${FAKE_RM_FAIL:-}" ]]; then
      return 1
    fi
  fi
  bash -c "$remote_command"
}
if [[ "$1" == status ]]; then
  status_attempt=$(grep -c '^minikube:status ' "$CLEANUP_LOG")
  # Real minikube exits 7 with every component stopped when the profile cannot be reached.
  if [[ "$SCENARIO" == status-error || "$status_attempt" -le "${FAKE_STATUS_FAILURES:-0}" ]]; then
    echo 'host: Stopped'
    exit 7
  fi
  if [[ "$SCENARIO" == stopped ]]; then
    echo 'host: Stopped'
  else
    echo 'host: Running'
  fi
  exit 0
fi
if [[ "$1" == node && "$2" == list ]]; then
  printf 'prod\t192.168.39.1\nprod-m02\t192.168.39.2\n'
  exit 0
fi
if [[ "$1" == ssh ]]; then
  node=""
  remote_command=""
  while (($#)); do
    if [[ "$1" == -n ]]; then
      node="$2"
      shift 2
    elif [[ "$1" == -- ]]; then
      shift
      remote_command="$*"
      break
    else
      shift
    fi
  done
  printf 'ssh:%s:%s\n' "$node" "$remote_command" >> "$CLEANUP_LOG"
  if [[ "$SCENARIO" == unreachable && "$node" == prod-m02 ]]; then
    exit 1
  fi
  # Real minikube ssh terminates every output line with CRLF; the cleanup script must strip it.
  remote_output "$node" "$remote_command" | sed 's/$/\r/'
  exit 0
fi
echo "Unexpected minikube command: $*" >&2
exit 1
MOCK

cat > "$tmpdir/bin/kubectl" <<'MOCK'
#!/bin/bash
set -euo pipefail
printf 'kubectl:%s\n' "$*" >> "$CLEANUP_LOG"
if [[ "$SCENARIO" == api-down ]]; then
  echo 'The connection to the server was refused' >&2
  exit 1
fi
case "$*" in
  '--context prod get nodes -o json')
    if [[ -n "${FAKE_NODES_FAIL:-}" ]]; then
      echo 'The connection to the server was refused' >&2
      exit 1
    fi
    if [[ -n "${FAKE_NODE_NOT_READY:-}" ]]; then
      cat "$FIXTURES/nodes-not-ready.json"
    else
      cat "$FIXTURES/nodes.json"
    fi ;;
  '--context prod get pv -o json') cat "$FIXTURES/pv.json" ;;
  '--context prod get pvc -A -o json') cat "$FIXTURES/pvc.json" ;;
  '--context prod get pods -A -o json') cat "$FIXTURES/pods.json" ;;
  '--context prod delete pv '*) exit 0 ;;
  *) echo "Unexpected kubectl command: $*" >&2; exit 1 ;;
esac
MOCK

cat > "$tmpdir/bin/df" <<'MOCK'
#!/bin/bash
set -euo pipefail
read -r percent used_kb < "$DISK_USAGE_FILE"
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'fake 1000000 %s 0 %s%% %s\n' "$used_kb" "$percent" "${@: -1}"
MOCK

cat > "$tmpdir/bin/crictl" <<'MOCK'
#!/bin/bash
set -euo pipefail
printf 'crictl:%s\n' "$*" >> "$CLEANUP_LOG"
echo 'Deleted: registry.example/unused:latest'
if [[ -n "${PRUNED_USAGE:-}" ]]; then
  printf '%s\n' "$PRUNED_USAGE" > "$DISK_USAGE_FILE"
fi
MOCK

cat > "$tmpdir/bin/sudo" <<'MOCK'
#!/bin/bash
exec "$@"
MOCK
chmod +x "$tmpdir/bin/minikube" "$tmpdir/bin/kubectl" "$tmpdir/bin/df" "$tmpdir/bin/crictl" "$tmpdir/bin/sudo"

setup_fixture() {
  rm -rf "$HOSTPATH_ROOT" "$DISK_PATH" "$tmpdir/outside-runner-z-work" "$tmpdir/x-runner-evil-work" "$tmpdir/sym-target"
  mkdir -p "$HOSTPATH_ROOT/qtile-runners" "$HOSTPATH_ROOT/base-runners" "$DISK_PATH" \
    "$tmpdir/outside-runner-z-work" "$tmpdir/x-runner-evil-work" "$tmpdir/sym-target"
  printf 'keep\n' > "$tmpdir/sym-target/file"
  local dir
  for dir in qtile-runners/arc-qtile-runner-abc-work \
    qtile-runners/arc-qtile-runner-def-work \
    qtile-runners/arc-qtile-runner-pend-work \
    qtile-runners/arc-qtile-runner-ghi-work \
    qtile-runners/arc-qtile-runner-jkl-work \
    qtile-runners/arc-qtile-runner-rel-old-work \
    qtile-runners/arc-qtile-runner-rel-fresh-work \
    qtile-runners/arc-qtile-runner-rel-retain-work \
    qtile-runners/arc-qtile-runner-pv-pend-work \
    qtile-runners/arc-qtile-runner-mno-work \
    qtile-runners/arc-qtile-runner-fresh-work \
    qtile-runners/tool-cache-runnerset \
    qtile-runners/other-dir \
    base-runners/hostpath-volume-runner-x-work; do
    mkdir -p "$HOSTPATH_ROOT/$dir"
    printf 'cache\n' > "$HOSTPATH_ROOT/$dir/file"
  done
  # Only the fresh dirs keep a recent mtime; everything else is older than the default 6h minimum age.
  find "$HOSTPATH_ROOT" -mindepth 2 -maxdepth 2 -type d ! -name '*fresh*' -exec touch -d '7 hours ago' {} +
  OLD_TS=$(date -u -d '8 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  FRESH_TS=$(date -u -d '10 minutes ago' +%Y-%m-%dT%H:%M:%SZ)

  cat > "$FIXTURES/nodes.json" <<'JSON'
{"items":[
  {"metadata":{"name":"prod"},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
  {"metadata":{"name":"prod-m02"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}
]}
JSON
  cat > "$FIXTURES/nodes-not-ready.json" <<'JSON'
{"items":[
  {"metadata":{"name":"prod"},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
  {"metadata":{"name":"prod-m02"},"status":{"conditions":[{"type":"Ready","status":"False"}]}}
]}
JSON
  cat > "$FIXTURES/pv.json" <<JSON
{"items":[
  {"metadata":{"name":"pv-ghi","creationTimestamp":"$OLD_TS"},"spec":{"persistentVolumeReclaimPolicy":"Retain","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-ghi-work"},"claimRef":{"namespace":"qtile-runners","name":"live-claim"}},"status":{"phase":"Bound"}},
  {"metadata":{"name":"pv-pend","creationTimestamp":"$OLD_TS"},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-pv-pend-work"},"claimRef":{"namespace":"qtile-runners","name":"arc-qtile-runner-pv-pend-work"}},"status":{"phase":"Pending"}},
  {"metadata":{"name":"pv-jkl","creationTimestamp":"$OLD_TS"},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-jkl-work"},"claimRef":{"namespace":"qtile-runners","name":"old-claim"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-rel-old","creationTimestamp":"$OLD_TS"},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-rel-old-work"},"claimRef":{"namespace":"qtile-runners","name":"arc-qtile-runner-rel-old-work"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-rel-fresh","creationTimestamp":"$FRESH_TS"},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-rel-fresh-work"},"claimRef":{"namespace":"qtile-runners","name":"arc-qtile-runner-rel-fresh-work"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$FRESH_TS"}},
  {"metadata":{"name":"pv-rel-retain","creationTimestamp":"$OLD_TS"},"spec":{"persistentVolumeReclaimPolicy":"Retain","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-rel-retain-work"},"claimRef":{"namespace":"qtile-runners","name":"arc-qtile-runner-rel-retain-work"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$OLD_TS"}}
]}
JSON
  cat > "$FIXTURES/pvc.json" <<'JSON'
{"items":[
  {"metadata":{"namespace":"qtile-runners","name":"arc-qtile-runner-def-work"},"status":{"phase":"Bound"}},
  {"metadata":{"namespace":"qtile-runners","name":"arc-qtile-runner-pend-work"},"status":{"phase":"Pending"}}
]}
JSON
  cat > "$FIXTURES/pods.json" <<JSON
{"items":[
  {"metadata":{"namespace":"qtile-runners","name":"runner-a"},"spec":{"volumes":[{"name":"work","persistentVolumeClaim":{"claimName":"arc-qtile-runner-mno-work"}}]}},
  {"metadata":{"namespace":"base-runners","name":"runner-b"},"spec":{"volumes":[{"name":"host","hostPath":{"path":"$HOSTPATH_ROOT/base-runners/hostpath-volume-runner-x-work"}},{"name":"cfg","configMap":{"name":"x"}}]}}
]}
JSON
}

reset_case() {
  : > "$CLEANUP_LOG"
  setup_fixture
  echo '60 1000' > "$DISK_USAGE_FILE"
  SCENARIO=healthy
}

run_cleanup() {
  bash "$repo_root/scripts/minikube/cleanup-nodes.sh" "$repo_root/runners/qtile/defaults.sh"
}

fail() {
  echo "$*" >&2
  exit 1
}
assert_dir_exists() {
  [[ -d "$1" ]] || fail "Expected directory to remain: $1"
}
assert_dir_missing() {
  [[ ! -e "$1" ]] || fail "Expected directory to be removed: $1"
}
assert_output_has() {
  grep -Fq -- "$2" <<<"$1" || fail "Missing output: $2"
}
assert_output_lacks() {
  ! grep -Fq -- "$2" <<<"$1" || fail "Unexpected output: $2"
}
assert_log_count() {
  local count
  count=$(grep -cF -- "$1" "$CLEANUP_LOG" || true)
  [[ "$count" -eq "$2" ]] || fail "Expected $2 log line(s) matching '$1', found $count."
}
assert_no_log() {
  if grep -Eq -- "$1" "$CLEANUP_LOG"; then
    fail "Unexpected log entry matching: $1"
  fi
}

ABC="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-abc-work"
DEF="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-def-work"
PEND="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-pend-work"
GHI="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-ghi-work"
PV_PEND="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-pv-pend-work"
JKL="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-jkl-work"
REL_OLD="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-rel-old-work"
REL_FRESH="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-rel-fresh-work"
REL_RETAIN="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-rel-retain-work"
MNO="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-mno-work"
FRESH="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-fresh-work"
TOOL_CACHE="$HOSTPATH_ROOT/qtile-runners/tool-cache-runnerset"
OTHER="$HOSTPATH_ROOT/qtile-runners/other-dir"
OTHER_NS="$HOSTPATH_ROOT/other-runners/arc-other-runner-xyz-work"
POD_HOSTPATH="$HOSTPATH_ROOT/base-runners/hostpath-volume-runner-x-work"

# The timers run without MINIKUBE_HOME; the script must default it like start.sh and keep an explicit value.
reset_case
env -u MINIKUBE_HOME XDG_DATA_HOME="$tmpdir/xdg-data" bash "$repo_root/scripts/minikube/cleanup-nodes.sh" "$repo_root/runners/qtile/defaults.sh" >/dev/null 2>&1
grep -qxF "minikube-home:$tmpdir/xdg-data/minikube" "$CLEANUP_LOG" || fail 'Cleanup must default MINIKUBE_HOME to the XDG data dir when unset.'
reset_case
MINIKUBE_HOME="$tmpdir/custom-minikube" bash "$repo_root/scripts/minikube/cleanup-nodes.sh" "$repo_root/runners/qtile/defaults.sh" >/dev/null 2>&1
grep -qxF "minikube-home:$tmpdir/custom-minikube" "$CLEANUP_LOG" || fail 'Cleanup must keep a pre-set MINIKUBE_HOME.'

# Non-runner namespace dirs are refused and prevent Released PV deletion.
reset_case
mkdir -p "$HOSTPATH_ROOT/other-runners/arc-other-runner-xyz-work"
printf 'cache\n' > "$HOSTPATH_ROOT/other-runners/arc-other-runner-xyz-work/file"
touch -d '7 hours ago' "$HOSTPATH_ROOT/other-runners/arc-other-runner-xyz-work"
run_status=0
output=$(run_cleanup 2>&1) || run_status=$?
[[ "$run_status" -eq 1 ]] || fail "Non-runner namespace dir must fail the run (exit $run_status)."
assert_dir_exists "$OTHER_NS"
assert_output_has "$output" "ERROR: refusing to touch '$OTHER_NS' on prod-m02"
assert_no_log 'delete pv'

# Orphan detection with PV/PVC/pod protection, Released Delete cleanup, min-age, tool-cache, and name pattern.
# The CRLF-terminated find output must still yield accepted candidates and parsed sizes.
reset_case
output=$(run_cleanup 2>&1)
assert_dir_missing "$ABC"
assert_dir_missing "$REL_OLD"
assert_output_lacks "$output" "refusing to touch"
assert_output_lacks "$output" "(0 bytes)"
assert_no_log 'tool-cache-runnerset'
assert_dir_exists "$DEF"
assert_dir_exists "$PEND"
assert_dir_exists "$GHI"
assert_dir_exists "$PV_PEND"
assert_dir_exists "$JKL"
assert_dir_exists "$REL_FRESH"
assert_dir_exists "$REL_RETAIN"
assert_dir_exists "$MNO"
assert_dir_exists "$POD_HOSTPATH"
assert_dir_exists "$FRESH"
assert_dir_exists "$TOOL_CACHE"
assert_dir_exists "$OTHER"
assert_log_count 'rm -rf --one-file-system' 1
grep -F 'rm -rf --one-file-system -- ' "$CLEANUP_LOG" | grep -Fq -- "$ABC" || fail "Expected $ABC in rm -rf command."
grep -F 'rm -rf --one-file-system -- ' "$CLEANUP_LOG" | grep -Fq -- "$REL_OLD" || fail "Expected $REL_OLD in rm -rf command."
assert_output_has "$output" "Removed orphaned $ABC on prod-m02"
assert_output_has "$output" "Removed orphaned $REL_OLD on prod-m02"
assert_output_has "$output" "WARNING: Released PV pv-jkl has reclaimPolicy Delete; leaving it and its hostPath data in place for manual review."
assert_output_has "$output" "WARNING: Released PV pv-rel-fresh has reclaimPolicy Delete; leaving it and its hostPath data in place for manual review."
assert_log_count 'kubectl:--context prod delete pv pv-rel-old' 1
assert_no_log 'delete pv (pv-jkl|pv-rel-fresh|pv-rel-retain|pv-ghi|pv-pend)'
assert_output_has "$output" "Deleted Released PV pv-rel-old (qtile-runners/arc-qtile-runner-rel-old-work)."
assert_no_log '^ssh:.*crictl'

# A second run is a no-op (simulate pv-rel-old already deleted).
reset_case
run_cleanup >/dev/null 2>&1
jq '.items |= map(select(.metadata.name != "pv-rel-old"))' "$FIXTURES/pv.json" > "$FIXTURES/pv-after.json"
mv "$FIXTURES/pv-after.json" "$FIXTURES/pv.json"
: > "$CLEANUP_LOG"
output=$(run_cleanup 2>&1)
assert_dir_exists "$DEF"
assert_output_lacks "$output" "Removed orphaned"
assert_log_count 'rm -rf --one-file-system' 0
assert_no_log 'delete pv'

# Min-age: a huge minimum age keeps even the orphan and the Released PV.
reset_case
MIN_AGE_MINUTES=100000 run_cleanup >/dev/null 2>&1
assert_dir_exists "$ABC"
assert_dir_exists "$REL_OLD"
assert_log_count 'rm -rf --one-file-system' 0
assert_no_log 'delete pv'

# Dry run reports orphan removal, Released PV deletion, and prune intent without deleting or pruning.
reset_case
echo '80 1000' > "$DISK_USAGE_FILE"
output=$(DRY_RUN=1 run_cleanup 2>&1)
assert_dir_exists "$ABC"
assert_dir_exists "$REL_OLD"
assert_output_has "$output" "DRY_RUN: would remove orphaned $ABC on prod-m02"
assert_output_has "$output" "DRY_RUN: would remove orphaned $REL_OLD on prod-m02"
assert_output_has "$output" "DRY_RUN: would delete Released PV pv-rel-old (qtile-runners/arc-qtile-runner-rel-old-work)."
assert_output_has "$output" "DRY_RUN: would prune unused images on prod-m02 (80% used)."
assert_log_count 'rm -rf --one-file-system' 0
assert_no_log 'delete pv'
assert_log_count 'crictl' 0

# Batching: orphans keep find order, are grouped by CLEANUP_BATCH_SIZE, and protected dirs never reach a batch.
B1="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-batch-1-work"
B2="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-batch-2-work"
B3="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-batch-3-work"
B4="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-batch-4-work"
B5="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-batch-5-work"
BATCH_FIND_OUTPUT="$ABC\n$DEF\n$B1\n$GHI\n$B2\n$MNO\n$B3\n$JKL\n$B4\n$POD_HOSTPATH\n$B5\n"
add_batch_orphans() {
  local n dir
  for n in 1 2 3 4 5; do
    dir="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-batch-$n-work"
    mkdir -p "$dir"
    printf 'cache\n' > "$dir/file"
    touch -d '7 hours ago' "$dir"
  done
}
assert_not_batched() {
  if grep '^ssh:prod-m02:sudo du' "$CLEANUP_LOG" | grep -Fq -- "$1"; then
    fail "Protected dir was sent to a batch: $1"
  fi
}

reset_case
add_batch_orphans
output=$(FAKE_FIND_OUTPUT="$BATCH_FIND_OUTPUT" CLEANUP_BATCH_SIZE=2 run_cleanup 2>&1)
assert_log_count 'rm -rf --one-file-system' 3
assert_log_count "rm -rf --one-file-system -- $ABC $B1" 1
assert_log_count "rm -rf --one-file-system -- $B2 $B3" 1
assert_log_count "rm -rf --one-file-system -- $B4 $B5" 1
assert_output_has "$output" "Batch 3 on prod-m02 removed 2 orphaned dir(s)"
assert_output_has "$output" "$DISK_PATH on prod-m02 is 60% used after batch 3."
for protected in "$DEF" "$GHI" "$JKL" "$MNO" "$POD_HOSTPATH"; do
  assert_not_batched "$protected"
done
assert_dir_missing "$B5"

# The default batch size sends all six orphans in one node call.
reset_case
add_batch_orphans
FAKE_FIND_OUTPUT="$BATCH_FIND_OUTPUT" run_cleanup >/dev/null 2>&1
assert_log_count 'rm -rf --one-file-system' 1
assert_log_count "rm -rf --one-file-system -- $ABC $B1 $B2 $B3 $B4 $B5" 1

# The per-run batch cap defers the rest to the next timer run.
reset_case
add_batch_orphans
output=$(FAKE_FIND_OUTPUT="$BATCH_FIND_OUTPUT" CLEANUP_BATCH_SIZE=2 MAX_CLEANUP_BATCHES=2 run_cleanup 2>&1)
assert_log_count 'rm -rf --one-file-system' 2
assert_dir_missing "$B3"
assert_dir_exists "$B4"
assert_dir_exists "$B5"
assert_output_has "$output" "Batch cap of 2 reached; leaving remaining orphaned dirs on prod-m02 for the next run."

# A failed batch stops deletion on that node, warns, and does not fail the run or skip later node steps.
reset_case
add_batch_orphans
echo '80 1000' > "$DISK_USAGE_FILE"
run_status=0
output=$(FAKE_FIND_OUTPUT="$BATCH_FIND_OUTPUT" CLEANUP_BATCH_SIZE=2 FAKE_RM_FAIL=1 run_cleanup 2>&1) || run_status=$?
[[ "$run_status" -eq 0 ]] || fail "A failed batch must not fail the run (exit $run_status)."
assert_output_has "$output" "WARNING: batch 1 on prod-m02 failed; stopping runner work dir cleanup on prod-m02."
assert_log_count 'rm -rf --one-file-system' 1
for dir in "$ABC" "$B1" "$B2" "$B3" "$B4" "$B5"; do
  assert_dir_exists "$dir"
done
# prod prunes first, then prod-m02 still runs its prune after the failed batch.
assert_log_count 'crictl:rmi --prune' 2

# The time budget is checked before each batch, so a slow batch ends the run before the next one.
reset_case
add_batch_orphans
output=$(FAKE_FIND_OUTPUT="$BATCH_FIND_OUTPUT" CLEANUP_BATCH_SIZE=2 CLEANUP_TIME_BUDGET_SECONDS=2 FAKE_RM_DELAY=2.1 run_cleanup 2>&1)
assert_log_count 'rm -rf --one-file-system' 1
assert_output_has "$output" "Time budget of 2s reached; leaving remaining orphaned dirs on prod-m02 for the next run."
assert_dir_exists "$B5"

# Dry run walks the same batches with read-only du calls and removes nothing.
reset_case
add_batch_orphans
output=$(DRY_RUN=1 FAKE_FIND_OUTPUT="$BATCH_FIND_OUTPUT" CLEANUP_BATCH_SIZE=2 run_cleanup 2>&1)
assert_dir_exists "$ABC"
assert_dir_exists "$B5"
assert_log_count 'rm -rf --one-file-system' 0
assert_log_count 'sudo du -sk' 3
assert_output_has "$output" "DRY_RUN: batch 3 on prod-m02 would remove 2 orphaned dir(s)"
assert_output_has "$output" "DRY_RUN: would remove orphaned $B5 on prod-m02"

# Path escape: candidates outside the hostpath tree must be refused, not touched.
reset_case
run_status=0
output=$(FAKE_FIND_OUTPUT="$HOSTPATH_ROOT/../x-runner-evil-work\n$tmpdir/outside-runner-z-work\n$HOSTPATH_ROOT/qtile-runners/../../outside-runner-z-work\n" run_cleanup 2>&1) || run_status=$?
[[ "$run_status" -eq 1 ]] || fail "Escaping candidates must fail the run (exit $run_status)."
assert_output_has "$output" "ERROR: refusing to touch '$HOSTPATH_ROOT/../x-runner-evil-work' on prod-m02"
assert_output_has "$output" "ERROR: refusing to touch '$tmpdir/outside-runner-z-work' on prod-m02"
assert_dir_exists "$tmpdir/x-runner-evil-work"
assert_dir_exists "$tmpdir/outside-runner-z-work"
assert_log_count 'rm -rf --one-file-system' 0
assert_no_log 'delete pv'
assert_dir_exists "$ABC"

# Symlink work dir: refused before du/rm and must not touch the symlink target or delete Released PVs.
reset_case
SYM="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-sym-work"
ln -s "$tmpdir/sym-target" "$SYM"
run_status=0
output=$(FAKE_FIND_OUTPUT="$SYM\n" run_cleanup 2>&1) || run_status=$?
[[ "$run_status" -eq 1 ]] || fail "Symlink candidate must fail the run (exit $run_status)."
assert_output_has "$output" "ERROR: refusing symlink $SYM"
assert_dir_exists "$tmpdir/sym-target"
[[ -f "$tmpdir/sym-target/file" ]] || fail "Symlink target contents must remain intact."
assert_log_count 'rm -rf --one-file-system' 0
assert_no_log 'delete pv'

# Empty kubectl list (pv, pvc, or pods): stop with no node calls and no deletions.
for empty_file in pv.json pvc.json pods.json; do
  reset_case
  echo '{"items":[]}' > "$FIXTURES/$empty_file"
  output=$(run_cleanup 2>&1)
  assert_output_has "$output" "PV, PVC, or pod list for Minikube profile 'prod' is empty; skipping node cleanup."
  assert_no_log '^ssh:'
  assert_no_log 'delete pv'
  assert_dir_exists "$ABC"
done

# Unreachable node skips Released PV deletion so no PV is lost before its node dirs are checked.
reset_case
SCENARIO=unreachable
output=$(run_cleanup 2>&1)
assert_output_has "$output" "Node prod-m02 unreachable, skipping."
assert_output_has "$output" "Skipping deletion of 1 Released PV(s)"
assert_no_log 'delete pv'
assert_dir_exists "$REL_OLD"

# Names outside the runner work dir pattern, including the shared tool cache, are never removed.
reset_case
run_status=0
output=$(FAKE_FIND_OUTPUT="$TOOL_CACHE\n$OTHER\n" run_cleanup 2>&1) || run_status=$?
[[ "$run_status" -eq 1 ]] || fail "Non-matching candidates must fail the run (exit $run_status)."
assert_output_has "$output" "ERROR: refusing to touch '$TOOL_CACHE' on prod-m02"
assert_output_has "$output" "ERROR: refusing to touch '$OTHER' on prod-m02"
assert_dir_exists "$TOOL_CACHE"
assert_dir_exists "$OTHER"
assert_log_count 'rm -rf --one-file-system' 0

# Unreachable API: no node or disk operations at all.
reset_case
SCENARIO=api-down
output=$(run_cleanup 2>&1)
assert_output_has "$output" "Could not list PVs, PVCs, or pods for Minikube profile 'prod'; skipping node cleanup."
assert_no_log '^ssh:'
assert_dir_exists "$ABC"

# Stopped cluster skips before any kubectl or ssh call.
reset_case
SCENARIO=stopped
output=$(run_cleanup 2>&1)
assert_output_has "$output" "Minikube profile 'prod' is not running; skipping node cleanup."
assert_no_log '^(ssh|kubectl):'

# Status failures before the last attempt are retried; success on the last attempt needs no fallback.
reset_case
output=$(FAKE_STATUS_FAILURES=3 run_cleanup 2>&1)
assert_log_count 'minikube:status -p prod' 4
assert_output_lacks "$output" "Could not determine Minikube profile"
assert_output_lacks "$output" "every node is Ready"
assert_output_has "$output" "Removed orphaned $ABC on prod-m02"
assert_dir_missing "$ABC"
assert_dir_exists "$DEF"

# STATUS_ATTEMPTS bounds the retries: one failure with two attempts still recovers.
reset_case
output=$(STATUS_ATTEMPTS=2 FAKE_STATUS_FAILURES=1 run_cleanup 2>&1)
assert_log_count 'minikube:status -p prod' 2
assert_dir_missing "$ABC"

# Persistent status failure proceeds only when kubectl reports every node Ready.
reset_case
SCENARIO=status-error
output=$(run_cleanup 2>&1)
assert_log_count 'minikube:status -p prod' 4
assert_output_has "$output" "Minikube status for 'prod' failed (exit 7) but every node is Ready; continuing with cleanup."
assert_output_has "$output" "Removed orphaned $ABC on prod-m02"
assert_dir_missing "$ABC"
assert_dir_exists "$DEF"

# Persistent status failure with kubectl failing skips before any PV/PVC/pod listing or node call.
reset_case
SCENARIO=status-error
output=$(STATUS_ATTEMPTS=2 FAKE_NODES_FAIL=1 run_cleanup 2>&1)
assert_output_has "$output" "Could not determine Minikube profile 'prod' status (exit 7) and nodes are not all Ready; skipping node cleanup."
assert_log_count 'minikube:status -p prod' 2
assert_log_count 'get nodes' 1
assert_no_log '^(ssh|kubectl:.*get (pv|pvc|pods))'
assert_log_count 'rm -rf' 0
assert_dir_exists "$ABC"

# Persistent status failure with a NotReady node skips with no node call or deletion.
reset_case
SCENARIO=status-error
output=$(FAKE_NODE_NOT_READY=1 run_cleanup 2>&1)
assert_output_has "$output" "Could not determine Minikube profile 'prod' status (exit 7) and nodes are not all Ready; skipping node cleanup."
assert_no_log '^ssh:'
assert_log_count 'rm -rf' 0
assert_dir_exists "$ABC"

# The fallback proceeds, but an unreachable node is still skipped without deletion.
reset_case
output=$(SCENARIO=unreachable FAKE_STATUS_FAILURES=99 run_cleanup 2>&1)
assert_output_has "$output" "every node is Ready; continuing with cleanup."
assert_output_has "$output" "Node prod-m02 unreachable, skipping."
assert_log_count 'ssh:prod-m02:sudo find' 0
assert_dir_exists "$ABC"

# Unreachable node is skipped, leaving its directories alone.
reset_case
SCENARIO=unreachable
output=$(run_cleanup 2>&1)
assert_output_has "$output" "Node prod-m02 unreachable, skipping."
assert_log_count 'ssh:prod-m02:sudo find' 0
assert_dir_exists "$ABC"

# Image prune is gated by the usage threshold. The fake disk is shared by both mock nodes, so
# prod prunes first (sees 75%) and prod-m02 then sees the post-prune 55%, under the 60% threshold, and does not prune.
reset_case
echo '75 1000' > "$DISK_USAGE_FILE"
output=$(PRUNED_USAGE='55 500' run_cleanup 2>&1)
assert_output_has "$output" "Pruned unused images on prod: 75% -> 55% used (512000 bytes freed)."
assert_log_count 'crictl:rmi --prune' 1

reset_case
FORCE_IMAGE_PRUNE=1 run_cleanup >/dev/null 2>&1
assert_log_count 'crictl:rmi --prune' 2

# Usage at exactly the threshold does not prune.
reset_case
echo '60 1000' > "$DISK_USAGE_FILE"
run_cleanup >/dev/null 2>&1
assert_log_count 'crictl' 0

# Usage just above the 60% threshold prunes on both nodes.
reset_case
echo '61 1000' > "$DISK_USAGE_FILE"
run_cleanup >/dev/null 2>&1
assert_log_count 'crictl:rmi --prune' 2

# Still above the high-water mark after prune: warn but succeed.
reset_case
echo '95 1000' > "$DISK_USAGE_FILE"
run_status=0
output=$(run_cleanup 2>&1) || run_status=$?
[[ "$run_status" -eq 0 ]] || fail "High-water warnings must not fail the run."
assert_output_has "$output" "WARNING: $DISK_PATH on prod-m02 is 95% used, above the 90% high-water mark."

# A held lock makes a second instance exit immediately without touching the cluster.
reset_case
(
  exec 8>"$XDG_RUNTIME_DIR/minikube-cleanup-prod.lock"
  flock 8
  touch "$tmpdir/lock-held"
  sleep 3
) &
holder_pid=$!
for _ in {1..50}; do
  [[ -e "$tmpdir/lock-held" ]] && break
  sleep 0.1
done
start=$(date +%s)
run_cleanup >/dev/null 2>&1
elapsed=$(( $(date +%s) - start ))
wait "$holder_pid"
(( elapsed < 2 )) || fail "A held lock must make the second instance exit immediately."
assert_no_log '^(minikube|kubectl):'
assert_dir_exists "$ABC"

# Invalid config is rejected before any action.
reset_case
run_status=0
HOSTPATH_ROOT='/tmp/has space' run_cleanup >/dev/null 2>&1 || run_status=$?
[[ "$run_status" -eq 1 ]] || fail "Unsafe HOSTPATH_ROOT must be rejected."
assert_no_log '^(minikube|kubectl):'

# Invalid batch settings are rejected before any action.
reset_case
run_status=0
CLEANUP_BATCH_SIZE=0 run_cleanup >/dev/null 2>&1 || run_status=$?
[[ "$run_status" -eq 1 ]] || fail "A zero batch size must be rejected."
assert_no_log '^(minikube|kubectl):'

# Invalid status settings are rejected before any action.
for setting in STATUS_ATTEMPTS=0 STATUS_ATTEMPTS=many STATUS_RETRY_DELAY_SECONDS=-1 STATUS_RETRY_DELAY_SECONDS=1.5; do
  reset_case
  run_status=0
  env "$setting" bash "$repo_root/scripts/minikube/cleanup-nodes.sh" "$repo_root/runners/qtile/defaults.sh" >/dev/null 2>&1 || run_status=$?
  [[ "$run_status" -eq 1 ]] || fail "Invalid $setting must be rejected (exit $run_status)."
  assert_no_log '^(minikube|kubectl):'
done

echo "Minikube node cleanup tests passed."
