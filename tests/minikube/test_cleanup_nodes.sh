#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
mkdir -p "$tmpdir/bin" "$tmpdir/runtime" "$tmpdir/fixtures"
unset DEFAULT_MINIKUBE_PROFILE DRY_RUN FORCE_IMAGE_PRUNE MIN_AGE_MINUTES PRUNED_USAGE
unset CLEANUP_BATCH_SIZE MAX_CLEANUP_BATCHES CLEANUP_TIME_BUDGET_SECONDS FAKE_RM_DELAY FAKE_RM_FAIL
unset STATUS_ATTEMPTS STATUS_RETRY_DELAY_SECONDS FAKE_STATUS_FAILURES FAKE_NODES_FAIL FAKE_NODE_NOT_READY
unset FAKE_PV_CONFLICT FAKE_CONTINUE_KIND FAKE_MISSING_NODE FAKE_FIND_FAIL_NS FAKE_SWAP_NS_SYMLINK FAKE_SCAN_OUTPUT
unset FAKE_PV_STUCK FAKE_DATE_STEP FAKE_REFRESH_FAIL FAKE_REFRESH_PROTECT FAKE_REPLACE_INODE FAKE_TOUCH_RECENT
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

# Fake minikube: the fake node filesystem lives on prod-m02 only; prod sees no candidates.
cat > "$tmpdir/bin/minikube" <<'MOCK'
#!/bin/bash
set -euo pipefail
printf 'minikube-home:%s\n' "${MINIKUBE_HOME:-unset}" >> "$CLEANUP_LOG"
[[ "$1" == ssh ]] || printf 'minikube:%s\n' "$*" >> "$CLEANUP_LOG"

remote_output() {
  local node=$1 remote_command=$2
  if [[ "$remote_command" == true ]]; then
    return 0
  fi
  if [[ "$remote_command" == *"find ."* ]]; then
    if [[ "$node" != prod-m02 ]]; then
      return 0
    fi
    if [[ -n "${FAKE_SCAN_OUTPUT:-}" ]]; then
      printf '%b' "$FAKE_SCAN_OUTPUT"
      return 0
    fi
  fi
  if [[ "$remote_command" == *"du -sk"* ]]; then
    if [[ -n "${FAKE_SWAP_NS_SYMLINK:-}" && -d "$HOSTPATH_ROOT/$FAKE_SWAP_NS_SYMLINK" && ! -L "$HOSTPATH_ROOT/$FAKE_SWAP_NS_SYMLINK" ]]; then
      rm -rf "$HOSTPATH_ROOT/$FAKE_SWAP_NS_SYMLINK"
      ln -s "$FIXTURES/../sym-target" "$HOSTPATH_ROOT/$FAKE_SWAP_NS_SYMLINK"
    fi
    if [[ -n "${FAKE_REPLACE_INODE:-}" && -d "$FAKE_REPLACE_INODE" ]]; then
      mv "$FAKE_REPLACE_INODE" "${FAKE_REPLACE_INODE}.old"
      mkdir -p "$FAKE_REPLACE_INODE"
      printf 'new-owner\n' > "$FAKE_REPLACE_INODE/file"
      touch -d '25 hours ago' "$FAKE_REPLACE_INODE"
    fi
    if [[ -n "${FAKE_TOUCH_RECENT:-}" && -d "$FAKE_TOUCH_RECENT" ]]; then
      touch "$FAKE_TOUCH_RECENT"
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
  if [[ "$SCENARIO" == node-list-fail ]]; then
    echo 'minikube node list error' >&2
    exit 1
  fi
  if [[ "$SCENARIO" == node-list-empty ]]; then
    exit 0
  fi
  if [[ -n "${FAKE_MISSING_NODE:-}" ]]; then
    printf 'prod\t192.168.39.1\n'
    exit 0
  fi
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
  # Real minikube ssh terminates every output line with CRLF.
  remote_output "$node" "$remote_command" | sed 's/$/\r/'
  exit 0
fi
echo "Unexpected minikube command: $*" >&2
exit 1
MOCK

# Wrapper around real find so tests can simulate a find failure for one namespace.
cat > "$tmpdir/bin/find" <<'MOCK'
#!/bin/bash
set -euo pipefail
if [[ -n "${FAKE_FIND_FAIL_NS:-}" && "$(basename -- "$PWD")" == "$FAKE_FIND_FAIL_NS" ]]; then
  echo "find: simulated permission denied in $PWD" >&2
  exit 1
fi
exec /usr/bin/find "$@"
MOCK

cat > "$tmpdir/bin/kubectl" <<'MOCK'
#!/bin/bash
set -euo pipefail
printf 'kubectl:%s\n' "$*" >> "$CLEANUP_LOG"
if [[ "$SCENARIO" == api-down ]]; then
  echo 'The connection to the server was refused' >&2
  exit 1
fi
emit_with_optional_continue() {
  local kind=$1 file=$2
  if [[ "${FAKE_CONTINUE_KIND:-}" == "$kind" ]]; then
    jq '.metadata = ((.metadata // {}) + {"continue":"eyJ2IjoibWV0YS5rOHMuaW8vdjEifQ=="})' "$file"
  else
    cat "$file"
  fi
}
case "$*" in
  '--context prod get nodes -o json')
    if [[ -n "${FAKE_NODES_FAIL:-}" ]]; then
      echo 'The connection to the server was refused' >&2
      exit 1
    fi
    if [[ -n "${FAKE_NODE_NOT_READY:-}" ]]; then
      emit_with_optional_continue nodes "$FIXTURES/nodes-not-ready.json"
    else
      emit_with_optional_continue nodes "$FIXTURES/nodes.json"
    fi ;;
  '--context prod get pv -o json') emit_with_optional_continue pv "$FIXTURES/pv.json" ;;
  '--context prod get pv '*' --ignore-not-found -o name')
    pv_target=${5}
    if [[ "${FAKE_PV_STUCK:-}" == "$pv_target" ]]; then
      echo "persistentvolume/$pv_target"
    fi
    exit 0 ;;
  '--context prod get pvc -A -o json')
    pvc_calls=$(grep -cF 'kubectl:--context prod get pvc -A -o json' "$CLEANUP_LOG" || true)
    if [[ -n "${FAKE_REFRESH_FAIL:-}" && "$pvc_calls" -ge 2 ]]; then
      echo 'api timeout' >&2
      exit 1
    fi
    if [[ -n "${FAKE_REFRESH_PROTECT:-}" && "$pvc_calls" -ge 2 ]]; then
      jq --arg name "$FAKE_REFRESH_PROTECT" '.items += [{"metadata":{"namespace":"qtile-runners","name":$name},"status":{"phase":"Bound"}}]' "$FIXTURES/pvc.json"
    else
      emit_with_optional_continue pvc "$FIXTURES/pvc.json"
    fi ;;
  '--context prod get pods -A -o json') emit_with_optional_continue pods "$FIXTURES/pods.json" ;;
  '--context prod delete --raw /api/v1/persistentvolumes/'*' -f -')
    body=$(cat)
    printf 'kubectl-delete-body:%s:%s\n' "$5" "$body" >> "$CLEANUP_LOG"
    pv_target=${5#/api/v1/persistentvolumes/}
    uid=$(jq -r '.preconditions.uid // ""' <<<"$body")
    rv=$(jq -r '.preconditions.resourceVersion // ""' <<<"$body")
    kind=$(jq -r '.kind // ""' <<<"$body")
    if [[ "$kind" != "DeleteOptions" || -z "$uid" || -z "$rv" ]]; then
      echo 'BadRequest: DeleteOptions preconditions uid and resourceVersion required' >&2
      exit 1
    fi
    if [[ -n "${FAKE_PV_CONFLICT:-}" && ( "$FAKE_PV_CONFLICT" == "all" || "$FAKE_PV_CONFLICT" == "$pv_target" ) ]]; then
      echo "Error from server (Conflict): the resourceVersion/uid precondition failed for PersistentVolume $pv_target" >&2
      exit 1
    fi
    echo '{"kind":"Status","apiVersion":"v1","status":"Success"}'
    exit 0 ;;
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
cat > "$tmpdir/bin/date" <<'MOCK'
#!/bin/bash
set -euo pipefail
if [[ "${1:-}" == '+%s' && -n "${FAKE_DATE_STEP:-}" ]]; then
  count_file="$FIXTURES/date-calls"
  calls=0
  [[ -f "$count_file" ]] && calls=$(cat "$count_file")
  calls=$((calls + 1))
  printf '%s\n' "$calls" > "$count_file"
  base=$(/usr/bin/date +%s)
  if [[ "$calls" -ge 8 ]]; then
    echo $((base + FAKE_DATE_STEP))
  else
    echo "$base"
  fi
  exit 0
fi
exec /usr/bin/date "$@"
MOCK

chmod +x "$tmpdir/bin/minikube" "$tmpdir/bin/find" "$tmpdir/bin/kubectl" "$tmpdir/bin/df" "$tmpdir/bin/crictl" "$tmpdir/bin/sudo" "$tmpdir/bin/date"

setup_fixture() {
  rm -rf "$HOSTPATH_ROOT" "$DISK_PATH" "$tmpdir/sym-target" "$FIXTURES/date-calls"
  mkdir -p "$HOSTPATH_ROOT/qtile-runners" "$HOSTPATH_ROOT/base-runners" "$DISK_PATH" "$tmpdir/sym-target"
  printf 'keep\n' > "$tmpdir/sym-target/file"
  local dir
  for dir in \
    qtile-runners/qtile-4fmvb-runner-abc12-work \
    qtile-runners/qtile-4fmvb-runner-def12-work \
    qtile-runners/qtile-4fmvb-runner-los12-work \
    qtile-runners/qtile-4fmvb-runner-pnd12-work \
    qtile-runners/qtile-4fmvb-runner-ghi12-work \
    qtile-runners/qtile-4fmvb-runner-tmp12-work \
    qtile-runners/qtile-4fmvb-runner-mnt12-work \
    qtile-runners/qtile-4fmvb-runner-pvp12-work \
    qtile-runners/qtile-4fmvb-runner-jkl12-work \
    qtile-runners/qtile-4fmvb-runner-noc12-work \
    qtile-runners/qtile-4fmvb-runner-r0ld1-work \
    qtile-runners/qtile-4fmvb-runner-rtmp1-work \
    qtile-runners/qtile-4fmvb-runner-rmis1-work \
    qtile-runners/qtile-4fmvb-runner-rfrs1-work \
    qtile-runners/qtile-4fmvb-runner-rret1-work \
    qtile-runners/qtile-4fmvb-runner-rcsi1-work \
    qtile-runners/qtile-4fmvb-runner-rnots-work \
    qtile-runners/qtile-4fmvb-runner-rrec1-work \
    qtile-runners/qtile-4fmvb-runner-mno12-work \
    qtile-runners/qtile-4fmvb-runner-eph12-work \
    qtile-runners/qtile-4fmvb-runner-pod12-work \
    qtile-runners/qtile-4fmvb-runner-frsh1-work \
    qtile-runners/arc-qtile-runner-abc-work \
    qtile-runners/tool-cache-runnerset \
    qtile-runners/other-dir \
    base-runners/base-9ab12-runner-hst12-work \
    base-runners/base-9ab12-runner-tmp12-work; do
    mkdir -p "$HOSTPATH_ROOT/$dir"
    printf 'cache\n' > "$HOSTPATH_ROOT/$dir/file"
  done
  # Most dirs are >24h old; frsh1 (orphan) and rrec1 (Released PV with recent folder) stay recent.
  find "$HOSTPATH_ROOT" -mindepth 2 -maxdepth 2 -type d ! -name '*frsh1*' ! -name '*rrec1*' -exec touch -d '25 hours ago' {} +
  OLD_TS=$(date -u -d '26 hours ago' +%Y-%m-%dT%H:%M:%SZ)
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
  {"metadata":{"name":"pv-ghi","uid":"uid-ghi","resourceVersion":"101","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-ghi12-work"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-ghi12-work"}},"status":{"phase":"Bound","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-tmp-bound","uid":"uid-tmp","resourceVersion":"102","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"/tmp/hostpath-provisioner/qtile-runners/qtile-4fmvb-runner-tmp12-work"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-tmp12-work"}},"status":{"phase":"Bound","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-mnt-bound","uid":"uid-mnt","resourceVersion":"103","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"/mnt/vda1/hostpath-provisioner/qtile-runners/qtile-4fmvb-runner-mnt12-work"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-mnt12-work"}},"status":{"phase":"Bound","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-pend","uid":"uid-pend","resourceVersion":"104","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"/tmp/hostpath-provisioner/qtile-runners/qtile-4fmvb-runner-pvp12-work"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-pvp12-work"}},"status":{"phase":"Pending","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-jkl","uid":"uid-jkl","resourceVersion":"105","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-jkl12-work"},"claimRef":{"namespace":"qtile-runners","name":"old-claim"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-noclaim","uid":"uid-noclaim","resourceVersion":"106","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"/tmp/hostpath-provisioner/qtile-runners/qtile-4fmvb-runner-noc12-work"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-rel-old","uid":"uid-rel-old","resourceVersion":"107","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-r0ld1-work"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-r0ld1-work"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-rel-tmp","uid":"uid-rel-tmp","resourceVersion":"108","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"/tmp/hostpath-provisioner/qtile-runners/qtile-4fmvb-runner-rtmp1-work"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-rtmp1-work"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-rel-mismatch","uid":"uid-rel-mis","resourceVersion":"109","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rmis1-work"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-other-work"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-rel-fresh","uid":"uid-rel-frs","resourceVersion":"110","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rfrs1-work"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-rfrs1-work"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$FRESH_TS"}},
  {"metadata":{"name":"pv-rel-retain","uid":"uid-rel-ret","resourceVersion":"111","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Retain","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rret1-work"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-rret1-work"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-rel-csi","uid":"uid-rel-csi","resourceVersion":"112","annotations":{"pv.kubernetes.io/provisioned-by":"csi.example.io"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","csi":{"driver":"csi.example.io","volumeHandle":"vol-1"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-rcsi1-work"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$OLD_TS"}},
  {"metadata":{"name":"pv-rel-nots","uid":"uid-rel-nots","resourceVersion":"113","creationTimestamp":"$OLD_TS","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rnots-work"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-rnots-work"}},"status":{"phase":"Released"}},
  {"metadata":{"name":"pv-rel-recent-dir","uid":"uid-rel-rec","resourceVersion":"114","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rrec1-work"},"claimRef":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-rrec1-work"}},"status":{"phase":"Released","lastPhaseTransitionTime":"$OLD_TS"}}
]}
JSON
  cat > "$FIXTURES/pvc.json" <<'JSON'
{"items":[
  {"metadata":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-def12-work"},"status":{"phase":"Bound"}},
  {"metadata":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-los12-work"},"status":{"phase":"Lost"}},
  {"metadata":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-pnd12-work"},"status":{"phase":"Pending"}}
]}
JSON
  cat > "$FIXTURES/pods.json" <<JSON
{"items":[
  {"metadata":{"namespace":"qtile-runners","name":"runner-a"},"spec":{"nodeName":"prod-m02","volumes":[{"name":"work","persistentVolumeClaim":{"claimName":"qtile-4fmvb-runner-mno12-work"}}]}},
  {"metadata":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-eph12"},"spec":{"nodeName":"prod-m02","volumes":[{"name":"work","ephemeral":{"volumeClaimTemplate":{"spec":{}}}}]}},
  {"metadata":{"namespace":"qtile-runners","name":"qtile-4fmvb-runner-pod12"},"spec":{"nodeName":"prod-m02","volumes":[]}},
  {"metadata":{"namespace":"base-runners","name":"runner-b"},"spec":{"nodeName":"prod-m02","volumes":[{"name":"host","hostPath":{"path":"$HOSTPATH_ROOT/base-runners/base-9ab12-runner-hst12-work"}},{"name":"host-tmp","hostPath":{"path":"/tmp/hostpath-provisioner/base-runners/base-9ab12-runner-tmp12-work"}},{"name":"cfg","configMap":{"name":"x"}}]}}
]}
JSON
}

reset_case() {
  : > "$CLEANUP_LOG"
  setup_fixture
  echo '60 1000' > "$DISK_USAGE_FILE"
  SCENARIO=healthy
}
run_cleanup() { bash "$repo_root/scripts/minikube/cleanup-nodes.sh" "$repo_root/runners/qtile/defaults.sh"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_dir_exists() { [[ -d "$1" ]] || fail "Expected directory to remain: $1"; }
assert_dir_missing() { [[ ! -e "$1" ]] || fail "Expected directory to be removed: $1"; }
assert_output_has() { grep -Fq -- "$2" <<<"$1" || fail "Missing output: $2"; }
assert_output_lacks() { ! grep -Fq -- "$2" <<<"$1" || fail "Unexpected output: $2"; }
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

ABC="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-abc12-work"
DEF="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-def12-work"
LOST="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-los12-work"
PEND="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-pnd12-work"
GHI="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-ghi12-work"
TMP_PV="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-tmp12-work"
MNT_PV="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-mnt12-work"
PV_PEND="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-pvp12-work"
JKL="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-jkl12-work"
NOCLAIM="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-noc12-work"
REL_OLD="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-r0ld1-work"
REL_TMP="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rtmp1-work"
REL_MISMATCH="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rmis1-work"
REL_FRESH="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rfrs1-work"
REL_RETAIN="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rret1-work"
REL_CSI="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rcsi1-work"
REL_NOTS="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rnots-work"
REL_RECENT="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-rrec1-work"
MNO="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-mno12-work"
EPHEM="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-eph12-work"
POD_NAME="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-pod12-work"
FRESH="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-frsh1-work"
NON_STRICT="$HOSTPATH_ROOT/qtile-runners/arc-qtile-runner-abc-work"
TOOL_CACHE="$HOSTPATH_ROOT/qtile-runners/tool-cache-runnerset"
OTHER="$HOSTPATH_ROOT/qtile-runners/other-dir"
POD_HOSTPATH="$HOSTPATH_ROOT/base-runners/base-9ab12-runner-hst12-work"
POD_TMP_HOSTPATH="$HOSTPATH_ROOT/base-runners/base-9ab12-runner-tmp12-work"

test_minikube_home_default_and_override() {
  reset_case
  env -u MINIKUBE_HOME XDG_DATA_HOME="$tmpdir/xdg-data" bash "$repo_root/scripts/minikube/cleanup-nodes.sh" "$repo_root/runners/qtile/defaults.sh" >/dev/null 2>&1
  grep -qxF "minikube-home:$tmpdir/xdg-data/minikube" "$CLEANUP_LOG" || fail 'Must default MINIKUBE_HOME to XDG_DATA_HOME/minikube.'
  reset_case
  MINIKUBE_HOME="$tmpdir/custom-minikube" bash "$repo_root/scripts/minikube/cleanup-nodes.sh" "$repo_root/runners/qtile/defaults.sh" >/dev/null 2>&1
  grep -qxF "minikube-home:$tmpdir/custom-minikube" "$CLEANUP_LOG" || fail 'Must preserve explicit MINIKUBE_HOME.'
}

test_non_runner_namespace_ignored_and_quoted_overrides() {
  reset_case
  local other_ns="$HOSTPATH_ROOT/other-runners/other-12345-runner-xyz12-work"
  mkdir -p "$other_ns"
  printf 'cache\n' > "$other_ns/file"
  touch -d '25 hours ago' "$other_ns"
  output=$(run_cleanup 2>&1)
  assert_dir_exists "$other_ns"
  assert_dir_missing "$REL_OLD"
  assert_log_count 'delete --raw /api/v1/persistentvolumes/pv-rel-old -f -' 1

  reset_case
  local quoted_repo="$tmpdir/quoted-repo"
  rm -rf "$quoted_repo"
  mkdir -p "$quoted_repo/scripts/minikube" "$quoted_repo/runners/qtile" "$quoted_repo/runners/single" "$quoted_repo/runners/plain"
  cp "$repo_root/scripts/minikube/cleanup-nodes.sh" "$quoted_repo/scripts/minikube/"
  cp "$repo_root/runners/qtile/defaults.sh" "$quoted_repo/runners/qtile/"
  printf 'namespaceOverride: "qtile-runners"\n' > "$quoted_repo/runners/qtile/values.runner-set.yaml"
  printf "namespaceOverride: 'single-runners'\n" > "$quoted_repo/runners/single/values.runner-set.yaml"
  printf 'namespaceOverride: plain-runners # comment\n' > "$quoted_repo/runners/plain/values.runner-set.yaml"
  mkdir -p "$HOSTPATH_ROOT/single-runners/single-ab123-runner-old12-work" "$HOSTPATH_ROOT/plain-runners/plain-cd456-runner-old34-work"
  touch -d '25 hours ago' "$HOSTPATH_ROOT/single-runners/single-ab123-runner-old12-work" "$HOSTPATH_ROOT/plain-runners/plain-cd456-runner-old34-work"
  bash "$quoted_repo/scripts/minikube/cleanup-nodes.sh" "$quoted_repo/runners/qtile/defaults.sh" >/dev/null 2>&1
  assert_dir_missing "$HOSTPATH_ROOT/single-runners/single-ab123-runner-old12-work"
  assert_dir_missing "$HOSTPATH_ROOT/plain-runners/plain-cd456-runner-old34-work"
}

test_strict_pattern_and_core_protection() {
  reset_case
  output=$(run_cleanup 2>&1)
  assert_dir_missing "$ABC"
  assert_dir_missing "$REL_OLD"
  assert_dir_missing "$REL_TMP"
  assert_output_lacks "$output" "(0 bytes)"
  assert_no_log 'tool-cache-runnerset'
  for kept in "$DEF" "$LOST" "$PEND" "$GHI" "$TMP_PV" "$MNT_PV" "$PV_PEND" \
    "$JKL" "$NOCLAIM" "$REL_MISMATCH" "$REL_FRESH" "$REL_RETAIN" "$REL_CSI" "$REL_NOTS" "$REL_RECENT" \
    "$MNO" "$EPHEM" "$POD_NAME" "$POD_HOSTPATH" "$POD_TMP_HOSTPATH" "$FRESH" "$NON_STRICT" "$TOOL_CACHE" "$OTHER"; do
    assert_dir_exists "$kept"
  done
  # shellcheck disable=SC2016
  assert_log_count 'rm -rf --one-file-system -- "./$n"' 1
  assert_log_count 'delete --raw /api/v1/persistentvolumes/pv-rel-old -f -' 1
  assert_log_count 'delete --raw /api/v1/persistentvolumes/pv-rel-tmp -f -' 1
  assert_no_log 'persistentvolumes/(pv-jkl|pv-noclaim|pv-rel-mismatch|pv-rel-fresh|pv-rel-retain|pv-rel-csi|pv-rel-nots|pv-rel-recent-dir|pv-ghi|pv-tmp-bound|pv-mnt-bound|pv-pend)'
  assert_output_has "$output" "Deleted Released PV pv-rel-old (qtile-runners/qtile-4fmvb-runner-r0ld1-work)."
  assert_output_has "$output" "Deleted Released PV pv-rel-tmp (qtile-runners/qtile-4fmvb-runner-rtmp1-work)."
  assert_output_has "$output" "Removed orphaned $ABC on prod-m02"
  assert_output_has "$output" "Removed orphaned $REL_OLD on prod-m02"
  assert_output_has "$output" "Removed orphaned $REL_TMP on prod-m02"
  assert_no_log '^ssh:.*crictl'

  # A second run is a no-op once deleted PVs are gone.
  reset_case
  run_cleanup >/dev/null 2>&1
  jq '.items |= map(select(.metadata.name != "pv-rel-old" and .metadata.name != "pv-rel-tmp"))' "$FIXTURES/pv.json" > "$FIXTURES/pv-after.json"
  mv "$FIXTURES/pv-after.json" "$FIXTURES/pv.json"
  : > "$CLEANUP_LOG"
  output=$(run_cleanup 2>&1)
  assert_dir_exists "$DEF"
  assert_output_lacks "$output" "Removed orphaned"
  assert_log_count 'rm -rf --one-file-system' 0
  assert_no_log 'delete --raw'

  # Default MIN_AGE_MINUTES is 24h (1440m): a 23h-old dir and PV must stay.
  reset_case
  touch -d '23 hours ago' "$ABC" "$REL_OLD"
  ts23=$(date -u -d '23 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  jq --arg ts "$ts23" '(.items[] | select(.metadata.name == "pv-rel-old") | .status.lastPhaseTransitionTime) = $ts' "$FIXTURES/pv.json" > "$FIXTURES/pv23.json"
  mv "$FIXTURES/pv23.json" "$FIXTURES/pv.json"
  run_cleanup >/dev/null 2>&1
  assert_dir_exists "$ABC"
  assert_dir_exists "$REL_OLD"
  assert_no_log 'persistentvolumes/pv-rel-old'
}

test_finding1_pv_precondition_conflict_and_order() {
  # Successful delete: PV raw DELETE with uid + resourceVersion runs BEFORE folder rm -rf.
  reset_case
  run_cleanup >/dev/null 2>&1
  grep -Fq 'kubectl-delete-body:/api/v1/persistentvolumes/pv-rel-old:{"apiVersion":"v1","kind":"DeleteOptions","preconditions":{"uid":"uid-rel-old","resourceVersion":"107"}}' "$CLEANUP_LOG" ||
    fail "Expected DeleteOptions preconditions uid+resourceVersion for pv-rel-old."
  pv_line=$(grep -nF 'delete --raw /api/v1/persistentvolumes/pv-rel-old' "$CLEANUP_LOG" | head -n1 | cut -d: -f1)
  rm_line=$(grep -nF 'rm -rf --one-file-system' "$CLEANUP_LOG" | head -n1 | cut -d: -f1)
  (( pv_line > 0 && rm_line > pv_line )) || fail "PV delete (line $pv_line) must run before folder removal (line $rm_line)."

  # Conflict (PV became Bound / resourceVersion changed): PV delete fails, folder stays, exit non-zero.
  reset_case
  run_status=0
  output=$(FAKE_PV_CONFLICT="pv-rel-old" run_cleanup 2>&1) || run_status=$?
  [[ "$run_status" -eq 1 ]] || fail "PV precondition conflict must exit 1 (got $run_status)."
  assert_dir_exists "$REL_OLD"
  assert_dir_missing "$REL_TMP"
  assert_output_has "$output" "could not delete Released PV pv-rel-old"
}

test_finding2_incomplete_continue_token() {
  for kind in nodes pv pvc pods; do
    reset_case
    run_status=0
    output=$(FAKE_CONTINUE_KIND="$kind" run_cleanup 2>&1) || run_status=$?
    [[ "$run_status" -eq 1 ]] || fail "Continue token on $kind must exit 1 (got $run_status)."
    assert_output_has "$output" "incomplete API list for $kind (continue token present)"
    assert_no_log '^ssh:'
    assert_no_log 'delete --raw'
    assert_dir_exists "$ABC"
    assert_dir_exists "$REL_OLD"
  done
}

test_finding2_missing_node_in_minikube_list() {
  reset_case
  run_status=0
  output=$(FAKE_MISSING_NODE=1 run_cleanup 2>&1) || run_status=$?
  [[ "$run_status" -eq 1 ]] || fail "Missing node in minikube node list must exit 1 (got $run_status)."
  assert_output_has "$output" "minikube node list is missing Kubernetes node 'prod-m02'"
  assert_no_log '^ssh:'
  assert_no_log 'delete --raw'
  assert_dir_exists "$ABC"
  assert_dir_exists "$REL_OLD"

  for bad_nodes in node-list-fail node-list-empty; do
    reset_case
    SCENARIO=$bad_nodes
    run_status=0
    run_cleanup >/dev/null 2>&1 || run_status=$?
    [[ "$run_status" -eq 1 ]] || fail "$bad_nodes must exit 1 (got $run_status)."
    assert_no_log '^ssh:'
    assert_no_log 'delete --raw'
    assert_dir_exists "$ABC"
    assert_dir_exists "$REL_OLD"
  done
}

test_finding2_failed_find_in_one_namespace() {
  reset_case
  run_status=0
  output=$(FAKE_FIND_FAIL_NS="base-runners" run_cleanup 2>&1) || run_status=$?
  [[ "$run_status" -eq 1 ]] || fail "Failed find in one namespace must exit 1 (got $run_status)."
  assert_output_has "$output" "could not scan runner work dirs on prod-m02"
  assert_no_log 'delete --raw'
  assert_no_log 'rm -rf --one-file-system'
  assert_dir_exists "$ABC"
  assert_dir_exists "$REL_OLD"
}

test_finding3_dot_segment_and_parent_hostpath() {
  # /./ in Bound PV and Pod hostPath must normalize and protect both dirs.
  reset_case
  local dot_pv_dir="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-dot01-work"
  local dot_pod_dir="$HOSTPATH_ROOT/base-runners/base-9ab12-runner-dot02-work"
  mkdir -p "$dot_pv_dir" "$dot_pod_dir"
  touch -d '25 hours ago' "$dot_pv_dir" "$dot_pod_dir"
  jq '.items += [{"metadata":{"name":"pv-dot","uid":"uid-dot","resourceVersion":"201","annotations":{"pv.kubernetes.io/provisioned-by":"k8s.io/minikube-hostpath"}},"spec":{"persistentVolumeReclaimPolicy":"Delete","hostPath":{"path":"/tmp/hostpath-provisioner/qtile-runners/./qtile-4fmvb-runner-dot01-work"}},"status":{"phase":"Bound"}}]' "$FIXTURES/pv.json" > "$FIXTURES/pv-dot.json"
  mv "$FIXTURES/pv-dot.json" "$FIXTURES/pv.json"
  jq '.items += [{"metadata":{"namespace":"base-runners","name":"pod-dot"},"spec":{"volumes":[{"name":"v","hostPath":{"path":"/mnt/vda1/hostpath-provisioner/./base-runners/./base-9ab12-runner-dot02-work"}}]}}]' "$FIXTURES/pods.json" > "$FIXTURES/pods-dot.json"
  mv "$FIXTURES/pods-dot.json" "$FIXTURES/pods.json"
  run_cleanup >/dev/null 2>&1
  assert_dir_exists "$dot_pv_dir"
  assert_dir_exists "$dot_pod_dir"

  # Pod mounting the parent namespace folder protects all orphan dirs and Released PVs under it.
  reset_case
  jq '.items += [{"metadata":{"namespace":"qtile-runners","name":"pod-parent"},"spec":{"volumes":[{"name":"v","hostPath":{"path":"/tmp/hostpath-provisioner/qtile-runners"}}]}}]' "$FIXTURES/pods.json" > "$FIXTURES/pods-parent.json"
  mv "$FIXTURES/pods-parent.json" "$FIXTURES/pods.json"
  run_cleanup >/dev/null 2>&1
  assert_dir_exists "$ABC"
  assert_dir_exists "$REL_OLD"
  assert_dir_exists "$REL_TMP"
  assert_no_log 'delete --raw'
  assert_log_count 'rm -rf --one-file-system' 0
}

test_finding3_newline_in_dir_name() {
  reset_case
  # Create a real directory whose name contains a literal newline ending in a valid runner work name,
  # plus a protected sibling directory with that exact second line's name.
  local nl_dir
  nl_dir="$HOSTPATH_ROOT/qtile-runners/$(printf 'evil\nqtile-4fmvb-runner-def12-work')"
  mkdir -p "$nl_dir"
  printf 'x\n' > "$nl_dir/file"
  touch -d '25 hours ago' "$nl_dir"
  run_cleanup >/dev/null 2>&1
  assert_dir_exists "$nl_dir"
  assert_dir_exists "$DEF"
  assert_dir_missing "$ABC"
}

test_finding3_namespace_replaced_by_symlink() {
  # Namespace folder replaced by a symlink AFTER scan and BEFORE delete_batch must be refused.
  reset_case
  run_status=0
  output=$(FAKE_SWAP_NS_SYMLINK="qtile-runners" run_cleanup 2>&1) || run_status=$?
  [[ "$run_status" -eq 1 ]] || fail "Symlinked namespace during run must exit 1 (got $run_status)."
  assert_output_has "$output" "ERROR: refusing symlink"
  assert_dir_exists "$tmpdir/sym-target"
  [[ -f "$tmpdir/sym-target/file" ]] || fail "Symlink target contents must stay intact."

  # Symlink work dir itself: refused before du/rm.
  reset_case
  local sym="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-sym12-work"
  ln -s "$tmpdir/sym-target" "$sym"
  run_status=0
  output=$(FAKE_SCAN_OUTPUT="old\tqtile-runners\tqtile-4fmvb-runner-sym12-work\t12345\n" run_cleanup 2>&1) || run_status=$?
  [[ "$run_status" -eq 1 ]] || fail "Symlink work dir must exit 1 (got $run_status)."
  assert_output_has "$output" "ERROR: refusing symlink"
  [[ -L "$sym" ]] || fail "Symlink itself must not be removed."
  [[ -f "$tmpdir/sym-target/file" ]] || fail "Symlink target contents must stay intact."
}

test_b2_storage_provisioner_tmp_and_per_node_hostpath() {
  # Verified minikube storage-provisioner /tmp mount on prod must NOT block prod-m02 cleanup.
  reset_case
  jq '.items += [{"metadata":{"namespace":"kube-system","name":"storage-provisioner"},"spec":{"nodeName":"prod","serviceAccountName":"storage-provisioner","containers":[{"name":"storage-provisioner","image":"gcr.io/k8s-minikube/storage-provisioner:v5"}],"volumes":[{"name":"tmp","hostPath":{"path":"/tmp"}}]}}]' "$FIXTURES/pods.json" > "$FIXTURES/pods-prov.json"
  mv "$FIXTURES/pods-prov.json" "$FIXTURES/pods.json"
  run_cleanup >/dev/null 2>&1
  assert_dir_missing "$ABC"
  assert_dir_missing "$REL_OLD"
  assert_log_count 'delete --raw /api/v1/persistentvolumes/pv-rel-old -f -' 1

  # A non-provisioner pod on prod mounting abc12's hostPath must NOT block abc12 on prod-m02.
  reset_case
  jq '.items += [{"metadata":{"namespace":"default","name":"other-pod"},"spec":{"nodeName":"prod","containers":[{"name":"c","image":"busybox"}],"volumes":[{"name":"v","hostPath":{"path":"/tmp/hostpath-provisioner/qtile-runners/qtile-4fmvb-runner-abc12-work"}}]}}]' "$FIXTURES/pods.json" > "$FIXTURES/pods-node.json"
  mv "$FIXTURES/pods-node.json" "$FIXTURES/pods.json"
  run_cleanup >/dev/null 2>&1
  assert_dir_missing "$ABC"

  # A spoofed storage-provisioner pod (wrong image) mounting /tmp on prod-m02 MUST still block cleanup.
  reset_case
  jq '.items += [{"metadata":{"namespace":"kube-system","name":"storage-provisioner"},"spec":{"nodeName":"prod-m02","serviceAccountName":"storage-provisioner","containers":[{"name":"storage-provisioner","image":"evil.example/fake:v1"}],"volumes":[{"name":"tmp","hostPath":{"path":"/tmp"}}]}}]' "$FIXTURES/pods.json" > "$FIXTURES/pods-spoof.json"
  mv "$FIXTURES/pods-spoof.json" "$FIXTURES/pods.json"
  run_cleanup >/dev/null 2>&1
  assert_dir_exists "$ABC"
  assert_dir_exists "$REL_OLD"
  assert_no_log 'delete --raw'
  assert_log_count 'rm -rf --one-file-system' 0
}

test_b3_refresh_refs_before_batch_after_60s() {
  local batch_scan
  add_batch_orphans_local() {
    local n dir
    for n in 1 2 3 4 5; do
      dir="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat0${n}-work"
      mkdir -p "$dir"
      printf 'cache\n' > "$dir/file"
      touch -d '25 hours ago' "$dir"
    done
  }
  build_scan() {
    local n
    for n in qtile-4fmvb-runner-abc12-work qtile-4fmvb-runner-bat01-work qtile-4fmvb-runner-bat02-work qtile-4fmvb-runner-bat03-work; do
      printf 'old\tqtile-runners\t%s\t%s\n' "$n" "$(stat -c '%i' "$HOSTPATH_ROOT/qtile-runners/$n")"
    done
  }
  reset_case
  add_batch_orphans_local
  batch_scan=$(build_scan)
  FAKE_SCAN_OUTPUT="$batch_scan" CLEANUP_BATCH_SIZE=2 FAKE_DATE_STEP=65 FAKE_REFRESH_PROTECT="qtile-4fmvb-runner-bat02-work" run_cleanup >/dev/null 2>&1
  assert_log_count 'kubectl:--context prod get pvc -A -o json' 2
  assert_dir_missing "$ABC"
  assert_dir_missing "$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat01-work"
  assert_dir_exists "$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat02-work"
  assert_dir_missing "$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat03-work"

  reset_case
  add_batch_orphans_local
  batch_scan=$(build_scan)
  run_status=0
  FAKE_SCAN_OUTPUT="$batch_scan" CLEANUP_BATCH_SIZE=2 FAKE_DATE_STEP=65 FAKE_REFRESH_FAIL=1 run_cleanup >/dev/null 2>&1 || run_status=$?
  [[ "$run_status" -eq 1 ]] || fail "Failed ref refresh must exit 1 (got $run_status)."
  assert_dir_missing "$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat01-work"
  assert_dir_exists "$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat02-work"
  assert_dir_exists "$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat03-work"
}

test_s4_wait_pv_gone_after_delete() {
  reset_case
  run_status=0
  output=$(PV_DELETE_WAIT_SECONDS=0 FAKE_PV_STUCK="pv-rel-old" run_cleanup 2>&1) || run_status=$?
  [[ "$run_status" -eq 1 ]] || fail "Stuck PV finalizer must exit 1 (got $run_status)."
  assert_output_has "$output" "still present after DELETE (finalizer pending)"
  assert_dir_exists "$REL_OLD"
  assert_dir_missing "$REL_TMP"
}

test_s5_inode_and_age_rechecked_before_rm() {
  # Directory replaced with a new inode between scan and delete_batch must not be removed.
  reset_case
  run_status=0
  output=$(FAKE_REPLACE_INODE="$ABC" run_cleanup 2>&1) || run_status=$?
  [[ "$run_status" -eq 1 ]] || fail "Replaced inode must exit 1 (got $run_status)."
  assert_output_has "$output" "inode changed"
  assert_dir_exists "$ABC"
  grep -qx 'new-owner' "$ABC/file" || fail "Replacement folder contents must stay intact."

  # Directory touched to a recent mtime between scan and delete_batch must not be removed.
  reset_case
  run_status=0
  output=$(FAKE_TOUCH_RECENT="$ABC" run_cleanup 2>&1) || run_status=$?
  [[ "$run_status" -eq 1 ]] || fail "Recently touched folder must exit 1 (got $run_status)."
  assert_output_has "$output" "folder too recent"
  assert_dir_exists "$ABC"

  # Scan uses one find invocation per namespace (not two).
  reset_case
  run_cleanup >/dev/null 2>&1
  find_count=$(grep -F 'ssh:prod-m02:' "$CLEANUP_LOG" | grep -o 'find \.' | wc -l)
  [[ "$find_count" -eq 1 ]] || fail "Expected 1 find command in scan_node, found $find_count."
}

test_finding4_csi_recent_folder_and_missing_transition() {
  reset_case
  output=$(run_cleanup 2>&1)
  # CSI volume kept (both PV and folder)
  assert_dir_exists "$REL_CSI"
  assert_no_log 'persistentvolumes/pv-rel-csi'
  assert_output_has "$output" "WARNING: Released PV pv-rel-csi has reclaimPolicy Delete"
  # Volume without lastPhaseTransitionTime kept despite old creationTimestamp
  assert_dir_exists "$REL_NOTS"
  assert_no_log 'persistentvolumes/pv-rel-nots'
  assert_output_has "$output" "WARNING: Released PV pv-rel-nots has reclaimPolicy Delete"
  # Volume with old transition time but recently modified folder kept (both PV and folder)
  assert_dir_exists "$REL_RECENT"
  assert_no_log 'persistentvolumes/pv-rel-recent-dir'
  assert_output_has "$output" "WARNING: Released PV pv-rel-recent-dir (qtile-runners/qtile-4fmvb-runner-rrec1-work) has a recently modified folder"
}

test_finding5_dry_run_lock_contention_fails() {
  # DRY_RUN=1 when lock is held must exit non-zero with a clear message.
  reset_case
  (
    exec 8>"$XDG_RUNTIME_DIR/minikube-cleanup-prod.lock"
    flock 8
    touch "$tmpdir/lock-held-dry"
    sleep 3
  ) &
  local holder_pid=$!
  for _ in {1..50}; do [[ -e "$tmpdir/lock-held-dry" ]] && break; sleep 0.1; done
  run_status=0
  output=$(DRY_RUN=1 run_cleanup 2>&1) || run_status=$?
  wait "$holder_pid"
  [[ "$run_status" -eq 1 ]] || fail "DRY_RUN=1 with held lock must exit 1 (got $run_status)."
  assert_output_has "$output" "ERROR: another cleanup run holds lock"
  assert_no_log '^(minikube|kubectl):'

  # Non-dry-run with held lock still exits 0 immediately without touching the cluster.
  reset_case
  (
    exec 8>"$XDG_RUNTIME_DIR/minikube-cleanup-prod.lock"
    flock 8
    touch "$tmpdir/lock-held-live"
    sleep 3
  ) &
  holder_pid=$!
  for _ in {1..50}; do [[ -e "$tmpdir/lock-held-live" ]] && break; sleep 0.1; done
  local start elapsed
  start=$(date +%s)
  run_cleanup >/dev/null 2>&1
  elapsed=$(( $(date +%s) - start ))
  wait "$holder_pid"
  (( elapsed < 2 )) || fail "Held lock must make live run exit immediately."
  assert_no_log '^(minikube|kubectl):'
  assert_dir_exists "$ABC"
}

test_batching_caps_time_budget_and_dry_run() {
  add_batch_orphans() {
    local n dir
    for n in 1 2 3 4 5; do
      dir="$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat0${n}-work"
      mkdir -p "$dir"
      printf 'cache\n' > "$dir/file"
      touch -d '25 hours ago' "$dir"
    done
  }
  local batch_scan=""
  build_batch_scan() {
    local d
    for d in abc12 def12 bat01 ghi12 bat02 mno12 bat03 jkl12 bat04 bat05; do
      printf 'old\tqtile-runners\tqtile-4fmvb-runner-%s-work\t%s\n' "$d" "$(stat -c '%i' "$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-${d}-work")"
    done
  }

  reset_case
  add_batch_orphans
  batch_scan=$(build_batch_scan)
  output=$(FAKE_SCAN_OUTPUT="$batch_scan" CLEANUP_BATCH_SIZE=2 run_cleanup 2>&1)
  assert_log_count 'rm -rf --one-file-system' 3
  assert_output_has "$output" "Batch 3 on prod-m02 removed 2 orphaned dir(s)"
  assert_output_has "$output" "$DISK_PATH on prod-m02 is 60% used after batch 3."
  assert_dir_missing "$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat05-work"
  assert_dir_exists "$DEF"

  # Batch cap defers remaining dirs.
  reset_case
  add_batch_orphans
  batch_scan=$(build_batch_scan)
  output=$(FAKE_SCAN_OUTPUT="$batch_scan" CLEANUP_BATCH_SIZE=2 MAX_CLEANUP_BATCHES=2 run_cleanup 2>&1)
  assert_log_count 'rm -rf --one-file-system' 2
  assert_dir_missing "$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat03-work"
  assert_dir_exists "$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat04-work"
  assert_output_has "$output" "Batch cap of 2 reached; leaving remaining orphaned dirs on prod-m02 for the next run."

  # Failed batch warns, stops dir cleanup on that node, does not fail run, still prunes images.
  reset_case
  add_batch_orphans
  batch_scan=$(build_batch_scan)
  echo '80 1000' > "$DISK_USAGE_FILE"
  run_status=0
  output=$(FAKE_SCAN_OUTPUT="$batch_scan" CLEANUP_BATCH_SIZE=2 FAKE_RM_FAIL=1 run_cleanup 2>&1) || run_status=$?
  [[ "$run_status" -eq 0 ]] || fail "Failed batch must not fail run (got $run_status)."
  assert_output_has "$output" "WARNING: batch 1 on prod-m02 failed; stopping runner work dir cleanup on prod-m02."
  assert_log_count 'rm -rf --one-file-system' 1
  assert_dir_exists "$ABC"
  assert_log_count 'crictl:rmi --prune' 2

  # Time budget ends run before next batch.
  reset_case
  add_batch_orphans
  batch_scan=$(build_batch_scan)
  output=$(FAKE_SCAN_OUTPUT="$batch_scan" CLEANUP_BATCH_SIZE=2 CLEANUP_TIME_BUDGET_SECONDS=2 FAKE_RM_DELAY=2.1 run_cleanup 2>&1)
  assert_log_count 'rm -rf --one-file-system' 1
  assert_output_has "$output" "Time budget of 2s reached; leaving remaining orphaned dirs on prod-m02 for the next run."
  assert_dir_exists "$HOSTPATH_ROOT/qtile-runners/qtile-4fmvb-runner-bat05-work"

  # Dry run reports PVs, batched dirs, and prune intent without deleting or pruning.
  reset_case
  echo '80 1000' > "$DISK_USAGE_FILE"
  output=$(DRY_RUN=1 run_cleanup 2>&1)
  assert_dir_exists "$ABC"
  assert_dir_exists "$REL_OLD"
  assert_output_has "$output" "DRY_RUN: would delete Released PV pv-rel-old (qtile-runners/qtile-4fmvb-runner-r0ld1-work)."
  assert_output_has "$output" "DRY_RUN: would remove orphaned $ABC on prod-m02"
  assert_output_has "$output" "DRY_RUN: would remove orphaned $REL_OLD on prod-m02"
  assert_output_has "$output" "DRY_RUN: would prune unused images on prod-m02 (80% used)."
  assert_log_count 'rm -rf --one-file-system' 0
  assert_no_log 'delete --raw'
  assert_log_count 'crictl' 0
}

test_cluster_status_unreachable_disk_prune_and_invalid_config() {
  # Empty API lists skip safely.
  for empty_file in pv.json pvc.json pods.json; do
    reset_case
    echo '{"items":[]}' > "$FIXTURES/$empty_file"
    output=$(run_cleanup 2>&1)
    assert_output_has "$output" "is empty; skipping node cleanup."
    assert_no_log '^ssh:'
    assert_no_log 'delete --raw'
    assert_dir_exists "$ABC"
  done

  # Unreachable node skips PV deletion and leaves node dirs alone.
  reset_case
  SCENARIO=unreachable
  output=$(run_cleanup 2>&1)
  assert_output_has "$output" "Node prod-m02 unreachable, skipping."
  assert_output_has "$output" "Skipping deletion of 3 Released PV(s)"
  assert_no_log 'delete --raw'
  assert_dir_exists "$REL_OLD"

  # Unreachable API skips with no node calls.
  reset_case
  SCENARIO=api-down
  output=$(run_cleanup 2>&1)
  assert_output_has "$output" "Could not list PVs, PVCs, or pods"
  assert_no_log '^ssh:'
  assert_dir_exists "$ABC"

  # Stopped cluster skips before any kubectl/ssh call.
  reset_case
  SCENARIO=stopped
  output=$(run_cleanup 2>&1)
  assert_output_has "$output" "Minikube profile 'prod' is not running; skipping node cleanup."
  assert_no_log '^(ssh|kubectl):'

  # Status retries and Ready fallback.
  reset_case
  output=$(FAKE_STATUS_FAILURES=3 run_cleanup 2>&1)
  assert_log_count 'minikube:status -p prod' 4
  assert_dir_missing "$ABC"

  reset_case
  SCENARIO=status-error
  output=$(run_cleanup 2>&1)
  assert_output_has "$output" "every node is Ready; continuing with cleanup."
  assert_dir_missing "$ABC"

  reset_case
  SCENARIO=status-error
  output=$(STATUS_ATTEMPTS=2 FAKE_NODES_FAIL=1 run_cleanup 2>&1)
  assert_output_has "$output" "nodes are not all Ready; skipping node cleanup."
  assert_no_log '^ssh:'

  reset_case
  SCENARIO=status-error
  output=$(FAKE_NODE_NOT_READY=1 run_cleanup 2>&1)
  assert_output_has "$output" "nodes are not all Ready; skipping node cleanup."
  assert_no_log '^ssh:'

  # Image prune threshold (60%), force prune, and high-water warning (90%).
  reset_case
  echo '75 1000' > "$DISK_USAGE_FILE"
  output=$(PRUNED_USAGE='55 500' run_cleanup 2>&1)
  assert_output_has "$output" "Pruned unused images on prod: 75% -> 55% used (512000 bytes freed)."
  assert_log_count 'crictl:rmi --prune' 1

  reset_case
  FORCE_IMAGE_PRUNE=1 run_cleanup >/dev/null 2>&1
  assert_log_count 'crictl:rmi --prune' 2

  reset_case
  echo '95 1000' > "$DISK_USAGE_FILE"
  run_status=0
  output=$(run_cleanup 2>&1) || run_status=$?
  [[ "$run_status" -eq 0 ]] || fail "High-water warning must not fail run."
  assert_output_has "$output" "WARNING: $DISK_PATH on prod-m02 is 95% used, above the 90% high-water mark."

  # Invalid config rejected before any action.
  for setting in "HOSTPATH_ROOT=/tmp/has space" "HOSTPATH_ROOT=/tmp/../etc" "CLEANUP_BATCH_SIZE=0" "STATUS_ATTEMPTS=0" "STATUS_RETRY_DELAY_SECONDS=-1"; do
    reset_case
    run_status=0
    env "$setting" bash "$repo_root/scripts/minikube/cleanup-nodes.sh" "$repo_root/runners/qtile/defaults.sh" >/dev/null 2>&1 || run_status=$?
    [[ "$run_status" -eq 1 ]] || fail "Invalid $setting must be rejected (exit $run_status)."
    assert_no_log '^(minikube|kubectl):'
  done
}

test_minikube_home_default_and_override
test_non_runner_namespace_ignored_and_quoted_overrides
test_strict_pattern_and_core_protection
test_finding1_pv_precondition_conflict_and_order
test_finding2_incomplete_continue_token
test_finding2_missing_node_in_minikube_list
test_finding2_failed_find_in_one_namespace
test_finding3_dot_segment_and_parent_hostpath
test_finding3_newline_in_dir_name
test_finding3_namespace_replaced_by_symlink
test_b2_storage_provisioner_tmp_and_per_node_hostpath
test_b3_refresh_refs_before_batch_after_60s
test_s4_wait_pv_gone_after_delete
test_s5_inode_and_age_rechecked_before_rm
test_finding4_csi_recent_folder_and_missing_transition
test_finding5_dry_run_lock_contention_fails
test_batching_caps_time_budget_and_dry_run
test_cluster_status_unreachable_disk_prune_and_invalid_config

echo "Minikube node cleanup tests passed."
