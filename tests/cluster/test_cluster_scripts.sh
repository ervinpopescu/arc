#!/usr/bin/env bash
# Offline regressions for cluster scripts, Minikube delegation, health check, and Make dispatch.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT
cd "$ROOT_DIR"

assert_absent() { ! grep -Fq -- "$1" "$2" || { echo "ERROR: unexpected '$1' in $2" >&2; exit 1; }; }
expect_fail() { local msg=$1; shift; ! "$@" >/dev/null 2>&1 || { echo "ERROR: $msg" >&2; exit 1; }; }

FAKE_BIN="$TEMP_DIR/bin"; FAKE_KUBECONFIG="$TEMP_DIR/k3s-prod.yaml"; mkdir -p "$FAKE_BIN"
printf 'apiVersion: v1\nkind: Config\n' > "$FAKE_KUBECONFIG"
cat > "$FAKE_BIN/minikube" <<'EOF'
#!/usr/bin/env bash
echo "ERROR: minikube must not run in k3s mode: $*" >&2; exit 99
EOF
printf '#!/usr/bin/env bash\ncat\n' > "$FAKE_BIN/envsubst"
cat > "$FAKE_BIN/kubectl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'kubectl KUBECONFIG=%s %s\n' "${KUBECONFIG:-unset}" "$*" >> "${MOCK_LOG:?}"
[[ " $* " == *" wait "* && " $* " == *" --ignore-not-found"* ]] && { echo "ERR: wait --ignore-not-found" >&2; exit 2; }
[[ " $* " == *" delete "* && " $* " == *" --all "* && " $* " == *" --field-selector"* ]] && { echo "ERR: --all --field-selector" >&2; exit 2; }
if [[ "$*" == *"apply "* && "$*" == *"-f -"* ]]; then
  body=$(cat)
  [[ -z "${APPLIED_LOG:-}" ]] || printf '%s\n---\n' "$body" >> "$APPLIED_LOG"
  if [[ "${SECRET_APPLY_FAIL:-0}" == "1" && "$body" == *"kind: Secret"* ]]; then
    echo "out ${LEAK_RAW:-} ${LEAK_B64:-}"; echo "err ${LEAK_RAW:-} ${LEAK_B64:-}" >&2; exit 1
  fi
  exit 0
fi
if [[ "$*" == *"annotate secret "*"kubectl.kubernetes.io/last-applied-configuration-"* ]]; then
  if [[ "${SECRET_ANNOTATE_FAIL:-0}" == "1" ]]; then
    echo "out ${LEAK_RAW:-} ${LEAK_B64:-}"; echo "err ${LEAK_RAW:-} ${LEAK_B64:-}" >&2; exit 1
  fi
  [[ -z "${LEGACY_ANN_FLAG:-}" ]] || rm -f "$LEGACY_ANN_FLAG"
  exit 0
fi
mode="${KUBE_MODE:-ok}"
case "$*" in
  *" version "*) [[ "$mode" != unreachable ]] || exit 1; echo "Client Version: v1.31.0" ;;
  *"create configmap arc-tool-maintenance-lock"*) [[ "$mode" != lock-held && "$mode" != terminating-ns ]] || exit 1 ;;
  *"get ns "*"metadata.name"*)
    [[ "$mode" == missing-ns ]] && exit 0
    [[ "$mode" == stuck-ns || "$mode" == stuck-ns-still-exists || "$mode" == terminating-ns ]] && echo "test-runners|Terminating" || echo "test-runners|Active" ;;
  *"get ns "*"status.phase"*) [[ "$mode" == stuck-ns || "$mode" == stuck-ns-still-exists || "$mode" == terminating-ns ]] && echo Terminating || echo Active ;;
  *"get ns "*) [[ -n "${NS_DELETED_FLAG:-}" && -f "$NS_DELETED_FLAG" ]] && exit 0; [[ "$mode" == missing-ns ]] || echo "namespace/test-runners" ;;
  *"delete ns "*) [[ "$mode" == stuck-ns || "$mode" == stuck-ns-still-exists || "$mode" == active-delete-fail ]] && exit 1; [[ -n "${NS_DELETED_FLAG:-}" ]] && : > "$NS_DELETED_FLAG" ;;
  *"wait --for=delete ns/"*) [[ "$mode" == stuck-ns && -n "${NS_DELETED_FLAG:-}" ]] && : > "$NS_DELETED_FLAG" ;;
  *"api-resources"*) printf 'configmaps\npods\n' ;;
  *"get configmaps"*) printf 'configmap/arc-tool-maintenance-lock\nconfigmap/sample\n' ;;
  *"get pods"*"-o name"*) [[ "$mode" == list-fail ]] && exit 23; printf 'pod/stuck-runner\n' ;;
  *"get pod/stuck-runner"*"finalizers"*) printf '[actions.github.com/runner]\n' ;;
  *"get pods -n arc-systems"*) echo "listener-1 Running" ;;
  *"get autoscalingrunnerset -A"*)
    case "${VERIFY_MODE:-ok}" in list-err) echo Forbidden >&2; exit 1 ;; desync|ephemeral-err) echo "base-runners/base" ;; esac ;;
  *"get autoscalingrunnerset -n base-runners base"*) echo "42" ;;
  *"get ephemeralrunnerset -n base-runners"*)
    case "${VERIFY_MODE:-ok}" in ephemeral-err) echo Forbidden >&2; exit 1 ;; desync) echo "99" ;; *) echo "42" ;; esac ;;
  *"get autoscalingrunnerset"*) [[ "$mode" == scale-set-installed ]] && echo "autoscalingrunnerset/qtile" || true ;;
  *"get pvc tool-cache-runnerset"*) [[ -n "${EXISTING_PVC_INFO:-}" ]] && printf '%s\n' "$EXISTING_PVC_INFO" || true ;;
  *"get pvc -n qtile-runners tool-cache-runnerset"*) [[ "${PVC_PHASE:-Bound}" == missing ]] && exit 1 || echo "${PVC_PHASE:-Bound}" ;;
  *"get pod -n qtile-runners debug"*)
    case "${DEBUG_POD_PHASE:-absent}" in absent) ;; error) exit 1 ;; *) echo "$DEBUG_POD_PHASE" ;; esac ;;
  *"get daemonset"*) echo "calico" ;;
  *"get configmap coredns"*) echo "prefetch 10" ;;
  *"get nodes -o json"*) echo '{"items":[{"metadata":{"name":"n1","labels":{"node-role":"worker"}}}]}' ;;
esac
EOF
cat > "$FAKE_BIN/helm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'helm KUBECONFIG=%s %s\n' "${KUBECONFIG:-unset}" "$*" >> "${MOCK_LOG:?}"
[[ "$*" == *"--password-stdin"* ]] && cat >/dev/null
case "$*" in
  *"plugin list"*) echo "diff 3.15.1" ;;
  *" status "*) [[ "${HELM_STATUS_MODE:-absent}" == present ]] ;;
  *" diff upgrade "*) exit "${HELM_DIFF_EXIT:-0}" ;;
esac
EOF
chmod +x "$FAKE_BIN"/*

unset CLUSTER_RUNTIME DEFAULT_MINIKUBE_PROFILE
export KUBECONFIG="$FAKE_KUBECONFIG" KUBE_CONTEXT=k3s-prod
run_k() { PATH="$FAKE_BIN:$PATH" "$@"; }

expect_fail "mock must reject wait --ignore-not-found" env MOCK_LOG="$TEMP_DIR/flag.log" "$FAKE_BIN/kubectl" wait --for=delete pod/x --ignore-not-found
expect_fail "mock must reject delete --all --field-selector" env MOCK_LOG="$TEMP_DIR/flag.log" "$FAKE_BIN/kubectl" delete configmap --all --field-selector metadata.name!=x

# --- 1. scripts/cluster/deploy.sh ---
DEPLOY_LOG="$TEMP_DIR/deploy.log"; APPLIED_LOG="$TEMP_DIR/applied.yaml"; DEPLOY_OUT="$TEMP_DIR/deploy.out"
PAT_MARKER="ghp_DUMMY_PAT_MARKER_987654321"; PAT_B64=$(printf '%s' "$PAT_MARKER" | base64 | tr -d '\n')
BLANK_INPUT=$'\n\n\n\n\n\n\n\n'

expect_fail "deploy.sh must fail when cluster unreachable" run_k env MOCK_LOG="$DEPLOY_LOG" KUBE_MODE=unreachable GITHUB_TOKEN="$PAT_MARKER" bash scripts/cluster/deploy.sh runners/base/defaults.sh </dev/null
LEGACY_ANN="$TEMP_DIR/legacy-ann"; : > "$LEGACY_ANN"
: > "$DEPLOY_LOG"; : > "$APPLIED_LOG"
run_k env MOCK_LOG="$DEPLOY_LOG" APPLIED_LOG="$APPLIED_LOG" LEGACY_ANN_FLAG="$LEGACY_ANN" GITHUB_TOKEN="$PAT_MARKER" bash scripts/cluster/deploy.sh runners/base/defaults.sh <<<"$BLANK_INPUT" >"$DEPLOY_OUT" 2>&1
[[ ! -e "$LEGACY_ANN" ]] || { echo "deploy.sh failed to clear legacy last-applied-configuration annotation" >&2; exit 1; }
for pat in "KUBECONFIG=$FAKE_KUBECONFIG --context k3s-prod version" "KUBECONFIG=$FAKE_KUBECONFIG --kube-context k3s-prod upgrade --install arc " \
  "KUBECONFIG=$FAKE_KUBECONFIG --kube-context k3s-prod upgrade --install base " "--context k3s-prod apply -f ./runners/base/manifests/tool-cache-pvc.yaml" \
  "--context k3s-prod apply --server-side --force-conflicts --field-manager=arc-deploy -f -" \
  "-n base-runners annotate secret pre-defined-secret kubectl.kubernetes.io/last-applied-configuration-" \
  "create configmap arc-tool-maintenance-lock" "delete configmap arc-tool-maintenance-lock"; do
  grep -Fq -- "$pat" "$DEPLOY_LOG"
done
grep -Fq "$PAT_B64" "$APPLIED_LOG"
for f in "stringData:" "$PAT_MARKER" "last-applied-configuration" "node-role" "nodeSelector"; do assert_absent "$f" "$APPLIED_LOG"; done
for f in "$PAT_MARKER" "node-role" "nodeSelector"; do assert_absent "$f" "$DEPLOY_LOG"; done
assert_absent "$PAT_MARKER" "$DEPLOY_OUT"
[[ $(grep -n 'apply -f ./runners/base/manifests/tool-cache-pvc.yaml' "$DEPLOY_LOG" | head -n1 | cut -d: -f1) -lt $(grep -n 'upgrade --install base ' "$DEPLOY_LOG" | head -n1 | cut -d: -f1) ]]

for fail_var in SECRET_APPLY_FAIL SECRET_ANNOTATE_FAIL; do
  : > "$DEPLOY_LOG"
  if run_k env MOCK_LOG="$DEPLOY_LOG" "$fail_var=1" LEAK_RAW="$PAT_MARKER" LEAK_B64="$PAT_B64" GITHUB_TOKEN="$PAT_MARKER" bash scripts/cluster/deploy.sh runners/base/defaults.sh <<<"$BLANK_INPUT" >"$DEPLOY_OUT" 2>&1; then
    echo "deploy.sh must fail on $fail_var" >&2; exit 1
  fi
  for file in "$DEPLOY_OUT" "$DEPLOY_LOG"; do assert_absent "$PAT_MARKER" "$file"; assert_absent "$PAT_B64" "$file"; done
done

# Conflicting RUNNER_NAMESPACE is rejected BEFORE installing the ARC controller.
: > "$DEPLOY_LOG"
expect_fail "deploy.sh must reject conflicting RUNNER_NAMESPACE before controller install" \
  run_k env MOCK_LOG="$DEPLOY_LOG" RUNNER_NAMESPACE=wrong-runners GITHUB_TOKEN="$PAT_MARKER" bash scripts/cluster/deploy.sh runners/base/defaults.sh <<<"$BLANK_INPUT"
for f in "upgrade --install arc " "diff upgrade arc " "create ns wrong-runners" "create configmap arc-tool-maintenance-lock"; do assert_absent "$f" "$DEPLOY_LOG"; done

# Existing RWX Minikube PVC preserved; incompatible capacity rejected; job-applier & helm-diff paths.
: > "$DEPLOY_LOG"
run_k env MOCK_LOG="$DEPLOY_LOG" EXISTING_PVC_INFO="tool-cache-runnerset|50Gi|ReadWriteMany" GITHUB_TOKEN="$PAT_MARKER" bash scripts/cluster/deploy.sh runners/base/defaults.sh <<<"$BLANK_INPUT" >"$DEPLOY_OUT"
grep -Fq "Preserving existing tool-cache PVC 'base-runners/tool-cache-runnerset' (50Gi, ReadWriteMany)." "$DEPLOY_OUT"
assert_absent "apply -f ./runners/base/manifests/tool-cache-pvc.yaml" "$DEPLOY_LOG"
: > "$DEPLOY_LOG"
run_k env MOCK_LOG="$DEPLOY_LOG" EXISTING_PVC_INFO="tool-cache-runnerset|50Gi|ReadWriteMany" bash scripts/arc/setup-qtile-tools.sh >"$DEPLOY_OUT"
grep -Fq "Preserving existing tool-cache PVC 'qtile-runners/tool-cache-runnerset' (50Gi, ReadWriteMany)." "$DEPLOY_OUT"
assert_absent "tool-cache-pvc.yaml" "$DEPLOY_LOG"
expect_fail "deploy.sh must reject incompatible existing PVC" run_k env MOCK_LOG="$DEPLOY_LOG" EXISTING_PVC_INFO="tool-cache-runnerset|10Gi|ReadWriteMany" GITHUB_TOKEN="$PAT_MARKER" bash scripts/cluster/deploy.sh runners/base/defaults.sh <<<"$BLANK_INPUT"
: > "$DEPLOY_LOG"
run_k env MOCK_LOG="$DEPLOY_LOG" GITHUB_TOKEN=dummy bash scripts/cluster/deploy.sh runners/job-applier/defaults.sh <<<"$BLANK_INPUT" >/dev/null
grep -Fq "upgrade --install job-applier " "$DEPLOY_LOG"; assert_absent "tool-cache-pvc.yaml" "$DEPLOY_LOG"
: > "$DEPLOY_LOG"
run_k env MOCK_LOG="$DEPLOY_LOG" HELM_STATUS_MODE=present HELM_DIFF_EXIT=0 GITHUB_TOKEN=dummy bash scripts/cluster/deploy.sh runners/job-applier/defaults.sh <<<"$BLANK_INPUT" >/dev/null
grep -Fq "diff upgrade arc " "$DEPLOY_LOG"; assert_absent "upgrade --install " "$DEPLOY_LOG"
: > "$DEPLOY_LOG"
run_k env MOCK_LOG="$DEPLOY_LOG" HELM_STATUS_MODE=present HELM_DIFF_EXIT=2 GITHUB_TOKEN=dummy bash scripts/cluster/deploy.sh runners/job-applier/defaults.sh <<<"$BLANK_INPUT" >/dev/null
grep -Fq "upgrade --install job-applier " "$DEPLOY_LOG"

# --- 2. scripts/cluster/undeploy.sh & cleanup-ns.sh (incl. Terminating ns without lock) ---
UNDEPLOY_LOG="$TEMP_DIR/undeploy.log"; UNDEPLOY_OUT="$TEMP_DIR/undeploy.out"; NS_FLAG="$TEMP_DIR/ns-deleted"
: > "$UNDEPLOY_LOG"; rm -f "$NS_FLAG"
run_k env MOCK_LOG="$UNDEPLOY_LOG" NS_DELETED_FLAG="$NS_FLAG" KUBE_MODE=stuck-ns FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true bash scripts/cluster/undeploy.sh runners/base/defaults.sh <<<$'y\n' >"$UNDEPLOY_OUT"
for pat in "KUBECONFIG=$FAKE_KUBECONFIG --kube-context k3s-prod uninstall base --namespace base-runners --ignore-not-found" \
  "--context k3s-prod delete secret pre-defined-secret -n base-runners --ignore-not-found" "--context k3s-prod -n base-runners patch pod/stuck-runner" \
  "delete configmap --field-selector metadata.name!=arc-tool-maintenance-lock --ignore-not-found" "delete configmap arc-tool-maintenance-lock"; do
  grep -Fq -- "$pat" "$UNDEPLOY_LOG"
done
grep -Fq "Namespace base-runners deleted" "$UNDEPLOY_OUT"
for case_spec in "active-delete-fail:y:api-resources" "stuck-ns:n:" "stuck-ns-still-exists:y:"; do
  IFS=':' read -r mode answer forbidden_log <<<"$case_spec"
  : > "$UNDEPLOY_LOG"; rm -f "$NS_FLAG"
  if run_k env MOCK_LOG="$UNDEPLOY_LOG" NS_DELETED_FLAG="$NS_FLAG" KUBE_MODE="$mode" FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true bash scripts/cluster/undeploy.sh runners/base/defaults.sh <<<"$answer" >"$UNDEPLOY_OUT" 2>&1; then
    echo "undeploy.sh must fail for $case_spec" >&2; exit 1
  fi
  assert_absent "Namespace base-runners deleted" "$UNDEPLOY_OUT"
  [[ -z "$forbidden_log" ]] || assert_absent "$forbidden_log" "$UNDEPLOY_LOG"
done

CLEANUP_LOG="$TEMP_DIR/cleanup.log"; : > "$CLEANUP_LOG"
expect_fail "cleanup-ns.sh must exit non-zero on cancel" run_k env MOCK_LOG="$CLEANUP_LOG" bash scripts/cluster/cleanup-ns.sh base-runners <<<$'n\n'
assert_absent "delete all --all" "$CLEANUP_LOG"
: > "$CLEANUP_LOG"
run_k env MOCK_LOG="$CLEANUP_LOG" bash scripts/cluster/cleanup-ns.sh base-runners <<<$'y\n' >/dev/null
grep -Fq -- "delete configmap --field-selector metadata.name!=arc-tool-maintenance-lock --ignore-not-found" "$CLEANUP_LOG"
[[ $(grep -n 'delete configmap arc-tool-maintenance-lock' "$CLEANUP_LOG" | tail -n1 | cut -d: -f1) -gt $(grep -n 'delete serviceaccount --all' "$CLEANUP_LOG" | head -n1 | cut -d: -f1) ]]
# Already-Terminating namespace skips lock creation and completes cleanup; absent exits 0.
: > "$CLEANUP_LOG"
run_k env MOCK_LOG="$CLEANUP_LOG" KUBE_MODE=terminating-ns bash scripts/cluster/cleanup-ns.sh base-runners <<<$'y\n' >/dev/null
assert_absent "create configmap arc-tool-maintenance-lock" "$CLEANUP_LOG"
grep -Fq -- "-n base-runners patch pod/stuck-runner" "$CLEANUP_LOG"
: > "$CLEANUP_LOG"
run_k env MOCK_LOG="$CLEANUP_LOG" KUBE_MODE=missing-ns bash scripts/cluster/cleanup-ns.sh base-runners </dev/null >/dev/null
assert_absent "create configmap" "$CLEANUP_LOG"; assert_absent "api-resources" "$CLEANUP_LOG"
# Non-zero kubectl list failure must abort with exact exit code and zero bulk deletes.
: > "$CLEANUP_LOG"; rc=0
run_k env MOCK_LOG="$CLEANUP_LOG" KUBE_MODE=list-fail bash scripts/cluster/cleanup-ns.sh base-runners <<<$'y\n' >"$UNDEPLOY_OUT" 2>&1 || rc=$?
[[ "$rc" -eq 23 ]] || { echo "cleanup-ns.sh exited $rc instead of 23 on list failure" >&2; exit 1; }
for f in "delete all" "delete pvc" "delete configmap --field-selector" "delete secret" "delete serviceaccount"; do assert_absent "$f" "$CLEANUP_LOG"; done
assert_absent "Cleanup complete" "$UNDEPLOY_OUT"

# --- 3. Minikube rollback scripts share cluster safety fixes ---
MK_BIN="$TEMP_DIR/mk-bin"; MK_LOG="$TEMP_DIR/mk.log"; mkdir -p "$MK_BIN"
cat > "$MK_BIN/minikube" <<'EOF'
#!/usr/bin/env bash
printf 'mk:%s:%s\n' "$*" "${DEFAULT_MINIKUBE_PROFILE:-unset}" >> "${MK_LOG:?}"
case "${1:-}" in status) echo Running ;; node) printf 'n1\nn2\n' ;; ssh) echo 'default via 192.0.2.1 dev eth0' ;; esac
EOF
chmod +x "$MK_BIN/minikube"
: > "$MK_LOG"; : > "$APPLIED_LOG"; : > "$LEGACY_ANN"
env PATH="$MK_BIN:$FAKE_BIN:$PATH" MOCK_LOG="$MK_LOG" MK_LOG="$MK_LOG" APPLIED_LOG="$APPLIED_LOG" LEGACY_ANN_FLAG="$LEGACY_ANN" KUBE_CONTEXT=staging DEFAULT_MINIKUBE_PROFILE=staging GITHUB_TOKEN="$PAT_MARKER" \
  bash scripts/minikube/deploy.sh runners/base/defaults.sh <<<"$BLANK_INPUT" >/dev/null
grep -Fq -- "--context staging apply --server-side --force-conflicts --field-manager=arc-deploy -f -" "$MK_LOG"
grep -Fq -- "-n base-runners annotate secret pre-defined-secret kubectl.kubernetes.io/last-applied-configuration-" "$MK_LOG"
[[ ! -e "$LEGACY_ANN" ]] || { echo "minikube deploy.sh failed to clear legacy annotation" >&2; exit 1; }
assert_absent "stringData:" "$APPLIED_LOG"; assert_absent "$PAT_MARKER" "$APPLIED_LOG"
: > "$MK_LOG"
expect_fail "minikube deploy.sh must reject mismatched RUNNER_NAMESPACE before controller install" \
  env PATH="$MK_BIN:$FAKE_BIN:$PATH" MOCK_LOG="$MK_LOG" MK_LOG="$MK_LOG" KUBE_CONTEXT=staging RUNNER_NAMESPACE=wrong-runners GITHUB_TOKEN="$PAT_MARKER" bash scripts/minikube/deploy.sh runners/base/defaults.sh <<<"$BLANK_INPUT"
assert_absent "upgrade --install arc " "$MK_LOG"
: > "$MK_LOG"; rm -f "$NS_FLAG"
env PATH="$MK_BIN:$FAKE_BIN:$PATH" MOCK_LOG="$MK_LOG" NS_DELETED_FLAG="$NS_FLAG" KUBE_MODE=stuck-ns FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true KUBE_CONTEXT='' DEFAULT_MINIKUBE_PROFILE=staging \
  bash scripts/minikube/undeploy.sh runners/base/defaults.sh <<<$'y\n' >/dev/null
grep -Fq -- "--context staging -n base-runners patch pod/stuck-runner" "$MK_LOG"
grep -Fq -- "delete configmap --field-selector metadata.name!=arc-tool-maintenance-lock --ignore-not-found" "$MK_LOG"
: > "$MK_LOG"
env PATH="$MK_BIN:$FAKE_BIN:$PATH" MOCK_LOG="$MK_LOG" KUBE_MODE=terminating-ns KUBE_CONTEXT='' DEFAULT_MINIKUBE_PROFILE=staging \
  bash scripts/minikube/cleanup-ns.sh base-runners <<<$'y\n' >/dev/null
assert_absent "create configmap" "$MK_LOG"; grep -Fq -- "--context staging -n base-runners patch pod/stuck-runner" "$MK_LOG"
: > "$MK_LOG"; rc=0
env PATH="$MK_BIN:$FAKE_BIN:$PATH" MOCK_LOG="$MK_LOG" KUBE_MODE=list-fail KUBE_CONTEXT='' DEFAULT_MINIKUBE_PROFILE=staging \
  bash scripts/minikube/cleanup-ns.sh base-runners <<<$'y\n' >"$UNDEPLOY_OUT" 2>&1 || rc=$?
[[ "$rc" -eq 23 ]] || { echo "minikube cleanup-ns.sh exited $rc instead of 23 on list failure" >&2; exit 1; }
for f in "delete all" "delete pvc" "delete configmap --field-selector" "delete secret" "delete serviceaccount"; do assert_absent "$f" "$MK_LOG"; done
assert_absent "Cleanup complete" "$UNDEPLOY_OUT"

# --- 4. scripts/arc/*-qtile-tools.sh & tests/cluster/verify_health.sh ---
QTILE_LOG="$TEMP_DIR/qtile.log"; : > "$QTILE_LOG"
run_k env MOCK_LOG="$QTILE_LOG" KUBE_MODE=scale-set-installed DEFAULT_MINIKUBE_PROFILE=prod bash scripts/arc/ensure-qtile-tools.sh >/dev/null
run_k env MOCK_LOG="$QTILE_LOG" DEFAULT_MINIKUBE_PROFILE=prod bash scripts/arc/cleanup-qtile-tools.sh <<<$'n\n' >/dev/null
grep -Fq "KUBECONFIG=$FAKE_KUBECONFIG --context k3s-prod -n qtile-runners get autoscalingrunnerset qtile" "$QTILE_LOG"; assert_absent "--context prod" "$QTILE_LOG"

HEALTH_LOG="$TEMP_DIR/health.log"; : > "$HEALTH_LOG"
run_k env MOCK_LOG="$HEALTH_LOG" PVC_PHASE=Bound DEBUG_POD_PHASE=absent bash tests/cluster/verify_health.sh >/dev/null
grep -Fq "KUBECONFIG=$FAKE_KUBECONFIG --context k3s-prod get pvc -n qtile-runners tool-cache-runnerset" "$HEALTH_LOG"; assert_absent " exec debug " "$HEALTH_LOG"
: > "$HEALTH_LOG"
run_k env MOCK_LOG="$HEALTH_LOG" PVC_PHASE=Bound DEBUG_POD_PHASE=Running bash tests/cluster/verify_health.sh >/dev/null
grep -Fq " -n qtile-runners exec debug " "$HEALTH_LOG"
expect_fail "verify_health must fail when PVC Pending" run_k env MOCK_LOG="$HEALTH_LOG" PVC_PHASE=Pending DEBUG_POD_PHASE=absent bash tests/cluster/verify_health.sh
expect_fail "verify_health must fail when debug pod Pending" run_k env MOCK_LOG="$HEALTH_LOG" PVC_PHASE=Bound DEBUG_POD_PHASE=Pending bash tests/cluster/verify_health.sh
for err_mode in list-err ephemeral-err; do
  expect_fail "verify_health must fail on $err_mode" run_k env MOCK_LOG="$HEALTH_LOG" VERIFY_MODE="$err_mode" PVC_PHASE=Bound DEBUG_POD_PHASE=absent bash tests/cluster/verify_health.sh
done
DESYNC_OUT="$TEMP_DIR/desync.out"
if run_k env MOCK_LOG="$HEALTH_LOG" VERIFY_MODE=desync PVC_PHASE=Bound DEBUG_POD_PHASE=absent bash tests/cluster/verify_health.sh >"$DESYNC_OUT" 2>&1; then
  echo "verify_health must fail on scale set desync" >&2; exit 1
fi
grep -Fq -- 'kubectl --context "k3s-prod" delete ephemeralrunnerset -n base-runners -l app.kubernetes.io/name=base' "$DESYNC_OUT"

# --- 5. Makefile single frozen runtime & context dispatch ---
MAKE_LOG="$TEMP_DIR/make-k3s.log"; : > "$MAKE_LOG"
run_k env MOCK_LOG="$MAKE_LOG" PVC_PHASE=Bound DEBUG_POD_PHASE=absent make --no-print-directory -s DEFAULT_MINIKUBE_PROFILE= deploy-infra get-vpa-recommendations test-cluster >/dev/null
for pat in "KUBECONFIG=$FAKE_KUBECONFIG --context k3s-prod version" "--context k3s-prod apply -f runners/base/manifests/prometheus-lite.yaml" \
  "--context k3s-prod -n kube-system rollout status deployment/metrics-server" "--context k3s-prod get vpa -A"; do
  grep -Fq -- "$pat" "$MAKE_LOG"
done
for runner in base qtile sftp-viewer infotb archnet-cfg job-applier; do
  deploy_plan=$(KUBE_CONTEXT=k3s-prod make --no-print-directory -n DEFAULT_MINIKUBE_PROFILE= "deploy-$runner")
  grep -Fq "./scripts/cluster/deploy.sh runners/$runner/defaults.sh" <<<"$deploy_plan"
  ! grep -Fq "minikube " <<<"$deploy_plan" || { echo "ERROR: k3s deploy-$runner invoked minikube" >&2; exit 1; }
  undeploy_plan=$(KUBE_CONTEXT=k3s-prod make --no-print-directory -n DEFAULT_MINIKUBE_PROFILE= "undeploy-$runner")
  grep -Fq "./scripts/cluster/undeploy.sh runners/$runner/defaults.sh" <<<"$undeploy_plan"
done

# Edge case 1: KUBE_CONTEXT=staging DEFAULT_MINIKUBE_PROFILE= keeps staging across infra AND Minikube runners.
MF_DIR="$TEMP_DIR/mf-edge"; mkdir -p "$MF_DIR/scripts/minikube" "$MF_DIR/scripts/lib" "$MF_DIR/runners/base" "$MF_DIR/runners/qtile"
cp "$ROOT_DIR/Makefile" "$MF_DIR/Makefile"
cp "$ROOT_DIR/scripts/lib/load-config.sh" "$MF_DIR/scripts/lib/load-config.sh"
printf 'DEFAULT_MINIKUBE_PROFILE=prod\n' > "$MF_DIR/.env"
# shellcheck disable=SC2016
{
  printf 'export DEFAULT_MINIKUBE_PROFILE="${DEFAULT_MINIKUBE_PROFILE:-prod}"\n' > "$MF_DIR/runners/qtile/defaults.sh"
  printf '#!/usr/bin/env bash\nsource "$(dirname "$0")/../lib/load-config.sh"\nload_project_config "$(dirname "$0")/../.."\nprintf "runner-deploy:rt=%%s:kc=%%s:mp=%%s\\n" "${CLUSTER_RUNTIME:-unset}" "${KUBE_CONTEXT:-unset}" "${DEFAULT_MINIKUBE_PROFILE:-unset}" >> "${MK_LOG:?}"\n' > "$MF_DIR/scripts/minikube/deploy.sh"
  printf '#!/usr/bin/env bash\nprintf "label:%%s\\n" "$1" >> "${MK_LOG:?}"\n' > "$MF_DIR/scripts/minikube/label-runner-nodes.py"
  printf '#!/usr/bin/env bash\nprintf "harden:%%s\\n" "${DEFAULT_MINIKUBE_PROFILE:-unset}" >> "${MK_LOG:?}"\n' > "$MF_DIR/scripts/minikube/harden-ssh.sh"
}
chmod +x "$MF_DIR/scripts/minikube"/*
: > "$MK_LOG"
env -u KUBECONFIG -u KUBE_CONTEXT -u CLUSTER_RUNTIME -u DEFAULT_MINIKUBE_PROFILE PATH="$MK_BIN:$FAKE_BIN:$PATH" MOCK_LOG="$MK_LOG" MK_LOG="$MK_LOG" \
  make --no-print-directory -s -C "$MF_DIR" KUBE_CONTEXT=staging DEFAULT_MINIKUBE_PROFILE= deploy-base >/dev/null
grep -Fq "mk:addons enable metrics-server -p staging:staging" "$MK_LOG"
grep -Fq "runner-deploy:rt=minikube:kc=staging:mp=staging" "$MK_LOG"
assert_absent "prod" "$MK_LOG"

# Edge case 1b: .env sets staging while CLI clears DEFAULT_MINIKUBE_PROFILE=; both infra AND runner freeze prod.
printf 'DEFAULT_MINIKUBE_PROFILE=staging\n' > "$MF_DIR/.env"
: > "$MK_LOG"
env -u KUBECONFIG -u KUBE_CONTEXT -u CLUSTER_RUNTIME -u DEFAULT_MINIKUBE_PROFILE PATH="$MK_BIN:$FAKE_BIN:$PATH" MOCK_LOG="$MK_LOG" MK_LOG="$MK_LOG" \
  make --no-print-directory -s -C "$MF_DIR" DEFAULT_MINIKUBE_PROFILE= deploy-base >/dev/null
grep -Fq "mk:addons enable metrics-server -p prod:prod" "$MK_LOG"
grep -Fq "runner-deploy:rt=minikube:kc=prod:mp=prod" "$MK_LOG"
assert_absent "staging" "$MK_LOG"

# Edge case 2: DEFAULT_MINIKUBE_PROFILE=k3s-prod alone resolves k3s consistently for infra AND runners.
k3s_from_profile=$(env -u KUBE_CONTEXT -u CLUSTER_RUNTIME make --no-print-directory -n DEFAULT_MINIKUBE_PROFILE=k3s-prod deploy-base)
grep -Fq "./scripts/cluster/deploy.sh runners/base/defaults.sh" <<<"$k3s_from_profile"
grep -Fq "rollout status deployment/metrics-server" <<<"$k3s_from_profile"
! grep -Fq "minikube" <<<"$k3s_from_profile" || { echo "ERROR: DEFAULT_MINIKUBE_PROFILE=k3s-prod mixed k3s and minikube" >&2; exit 1; }

# Edge case 3: conflicting KUBE_CONTEXT vs DEFAULT_MINIKUBE_PROFILE and invalid/multi-word CLUSTER_RUNTIME rejected.
expect_fail "Makefile must reject conflicting contexts under minikube" env CLUSTER_RUNTIME=minikube KUBE_CONTEXT=staging DEFAULT_MINIKUBE_PROFILE=prod make --no-print-directory -n deploy-base
expect_fail "Makefile must reject conflicting contexts under k3s" env CLUSTER_RUNTIME=k3s KUBE_CONTEXT=k3s-prod DEFAULT_MINIKUBE_PROFILE=prod make --no-print-directory -n deploy-base
for bad_rt in bogus "k3s minikube" " k3s" "k3s " " "; do
  expect_fail "Makefile must reject CLUSTER_RUNTIME='$bad_rt'" env CLUSTER_RUNTIME="$bad_rt" KUBE_CONTEXT=k3s-prod make --no-print-directory -n deploy-base
done

echo "Cluster-agnostic script and Make tests passed."
