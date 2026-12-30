#!/usr/bin/env bash
# Static grep patterns intentionally use literal forms.
# shellcheck disable=SC2016
set -euo pipefail
unset KUBE_CONTEXT DEFAULT_MINIKUBE_PROFILE CLUSTER_RUNTIME

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
DEPLOY="$ROOT_DIR/scripts/minikube/deploy.sh"
UNDEPLOY="$ROOT_DIR/scripts/minikube/undeploy.sh"
CLUSTER_DEPLOY="$ROOT_DIR/scripts/cluster/deploy.sh"
CLUSTER_UNDEPLOY="$ROOT_DIR/scripts/cluster/undeploy.sh"
CLUSTER_CLEANUP="$ROOT_DIR/scripts/cluster/cleanup-ns.sh"
MAKEFILE="$ROOT_DIR/Makefile"

# Context and chart pinning must be explicit at every Kubernetes/Helm boundary.
grep -Fq 'KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"' "$DEPLOY"
grep -Fq 'KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"' "$CLUSTER_DEPLOY"
grep -Fq 'KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"' "$CLUSTER_UNDEPLOY"
grep -Fq 'KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"' "$CLUSTER_CLEANUP"
grep -Fq 'KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"' "$ROOT_DIR/scripts/arc/setup-qtile-tools.sh"
grep -Fq 'KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"' "$ROOT_DIR/scripts/arc/ensure-qtile-tools.sh"
grep -Fq 'KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"' "$ROOT_DIR/scripts/arc/cleanup-qtile-tools.sh"
grep -Fq 'KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"' "$ROOT_DIR/tests/cluster/verify_health.sh"
grep -Fq 'load_project_config' "$DEPLOY"
grep -Fq 'load_project_config' "$CLUSTER_DEPLOY"
grep -Fq 'load_project_config' "$CLUSTER_UNDEPLOY"
grep -Fq 'load_project_config' "$CLUSTER_CLEANUP"
grep -Fq 'load_project_config' "$ROOT_DIR/scripts/arc/setup-qtile-tools.sh"
grep -Fq 'load_project_config' "$ROOT_DIR/scripts/arc/cleanup-qtile-tools.sh"
grep -Fq 'cluster/cleanup-ns.sh' "$ROOT_DIR/scripts/minikube/cleanup-ns.sh"
grep -Fq 'cluster/undeploy.sh' "$UNDEPLOY"
assert_no_match() {
  if grep "$@"; then
    echo "ERROR: unexpected match for: grep $*" >&2
    exit 1
  fi
}

assert_no_match -Fq 'export $(grep -v' "$DEPLOY"
assert_no_match -Fq 'export $(grep -v' "$CLUSTER_DEPLOY"
assert_no_match -rnE '(^|[[:space:]])minikube([[:space:]]|$)' "$ROOT_DIR/scripts/cluster/"
assert_no_match -rnE 'node-role[:=]' "$ROOT_DIR/scripts/cluster/" "$ROOT_DIR/runners/"
assert_no_match -rnF 'ReadWriteMany' "$ROOT_DIR/runners/"
grep -Fq 'minikube start -p "$$profile" --keep-context' "$MAKEFILE"
grep -Fq 'helm --kube-context "$KUBE_CONTEXT" diff upgrade' "$DEPLOY"
grep -Fq 'helm --kube-context "$KUBE_CONTEXT" diff upgrade' "$CLUSTER_DEPLOY"
grep -Fq -- '--version "$ARC_CHART_VERSION"' "$DEPLOY"
grep -Fq -- '--version "$ARC_CHART_VERSION"' "$CLUSTER_DEPLOY"
grep -Fq 'readonly ARC_CHART_VERSION="0.14.2"' "$DEPLOY"
grep -Fq 'readonly ARC_CHART_VERSION="0.14.2"' "$CLUSTER_DEPLOY"
grep -Fq 'if [[ -n "${TOOLCACHE_PVC_YAML:-}" ]]' "$DEPLOY"
grep -Fq 'if [[ -n "${TOOLCACHE_PVC_YAML:-}" ]]' "$CLUSTER_DEPLOY"
assert_no_match -Fq 'export TOOLCACHE_PVC_YAML="./runners/base/tool-cache-pvc.yaml"' "$DEPLOY"
for defaults in base qtile job-applier sftp-viewer infotb archnet-cfg; do
  grep -q '^export DEFAULT_RUNNERSET_INSTALLATION_NAME=' "$ROOT_DIR/runners/$defaults/defaults.sh"
done
for defaults in job-applier sftp-viewer infotb archnet-cfg; do
  assert_no_match -q 'TOOLCACHE_PVC_YAML' "$ROOT_DIR/runners/$defaults/defaults.sh"
done
for defaults in base qtile job-applier sftp-viewer infotb archnet-cfg; do
  selected=$(DEFAULT_MINIKUBE_PROFILE=staging bash -c "source '$ROOT_DIR/runners/$defaults/defaults.sh'; printf '%s' \"\$DEFAULT_MINIKUBE_PROFILE\"")
  [[ "$selected" == staging ]]
done

# Shared controller and tool data are protected from runner teardown/jobs.
grep -Fq 'REMOVE_CONTROLLER' "$CLUSTER_UNDEPLOY"
grep -Fq 'readOnly: true' "$ROOT_DIR/runners/qtile/values.runner-set.yaml"
grep -Fq 'name: prepared-tool-cache' "$ROOT_DIR/runners/qtile/values.runner-set.yaml"
grep -Fq 'emptyDir:' "$ROOT_DIR/runners/qtile/values.runner-set.yaml"
grep -Fq 'sizeLimit:' "$ROOT_DIR/runners/qtile/values.runner-set.yaml"
grep -Fq 'autoscalingrunnerset' "$ROOT_DIR/scripts/arc/cleanup-qtile-tools.sh"

audit_recipe=$(make --no-print-directory -n -C "$ROOT_DIR" test-audit)
grep -Fxq './tests/images/test_images_missing.sh' <<<"$audit_recipe"

# CI publishes the tested artifact and never rebuilds in publish.
WORKFLOW="$ROOT_DIR/.github/workflows/build-images.yaml"
grep -Fq 'pull_request:' "$WORKFLOW"
grep -Fq 'contents: read' "$WORKFLOW"
grep -Fq 'make test-audit' "$WORKFLOW"
grep -Fq 'actions/upload-artifact@v4' "$WORKFLOW"
grep -Fq 'docker load --input runner-images.tar' "$WORKFLOW"
publish_block=$(sed -n '/^  publish:/,$p' "$WORKFLOW")
assert_no_match -Fq 'docker/build-push-action' <<<"$publish_block"
python3 - "$WORKFLOW" <<'PY'
import pathlib
import sys
import yaml

data = yaml.safe_load(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
on_cfg = data.get("on") or data.get(True)
assert ".github/workflows/cleanup-images.yaml" in on_cfg["push"]["paths"]
assert ".github/workflows/cleanup-images.yaml" in on_cfg["pull_request"]["paths"]
PY

# Exercise uninstall error handling and locking with mocked commands.
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT
mkdir -p "$TEMP_DIR/bin"
cat > "$TEMP_DIR/bin/helm" <<'EOF'
#!/usr/bin/env bash
printf 'helm %s\n' "$*" >> "${MOCK_LOG:?}"
case "${HELM_MODE:-success}" in
  success) exit 0 ;;
  absent)
    grep -Fq -- '--ignore-not-found' <<<"$*"
    # Native Helm suppresses this diagnostic when --ignore-not-found is used.
    exit 0
    ;;
  error) echo 'Error: permission denied' >&2; exit 7 ;;
  mixed) echo 'Error: permission denied: resource not found' >&2; exit 7 ;;
  multiline) printf '%s\n%s\n' 'Error: release: not found' 'Error: permission denied' >&2; exit 7 ;;
esac
EOF
cat > "$TEMP_DIR/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "${MOCK_LOG:?}"
mode="${KUBE_MODE:-}"
if [[ "$mode" == lock-held || "$mode" == runner-lock-held ]] && [[ "$*" == *"create configmap"* ]]; then
  exit 1
fi
if [[ " $* " == *" wait "* && " $* " == *" --ignore-not-found"* ]]; then
  echo "ERROR: kubectl wait does not support --ignore-not-found" >&2; exit 2
fi
if [[ " $* " == *" delete "* && " $* " == *" --all "* && " $* " == *" --field-selector"* ]]; then
  echo "ERROR: kubectl delete rejects --all with --field-selector" >&2; exit 2
fi
if [[ "$*" == *"get ns"* ]]; then
  case "$mode" in
    missing-ns) exit 0 ;;
    ns-error)
      echo 'Error from server (Forbidden): namespaces is forbidden' >&2
      exit 1
      ;;
    *)
      grep -Fq 'delete ns ' "${MOCK_LOG:?}" || echo 'namespace/qtile-runners'
      ;;
  esac
fi
if [[ "$*" == *"get autoscalingrunnerset"* ]]; then
  case "$mode" in
    scale-set) echo 'autoscalingrunnerset/qtile' ;;
    no-crd)
      echo "the server doesn't have a resource type autoscalingrunnerset" >&2
      exit 1
      ;;
    permission)
      echo 'Error from server (Forbidden): autoscalingrunnersets is forbidden' >&2
      exit 1
      ;;
    scale-set-missing)
      [[ "$*" == *"autoscalingrunnerset qtile"* ]] || exit 0
      echo 'Error from server (NotFound): autoscalingrunnersets.actions.github.com "qtile" not found' >&2
      exit 1
      ;;
    scale-set-error)
      echo 'Error from server (Forbidden): endpoint not found in policy' >&2
      exit 7
      ;;
  esac
fi
if [[ "$*" == *"get pods"* ]]; then
  case "$mode" in
    runner-pod) echo 'qtile-runner-abc' ;;
    pod-permission)
      echo 'Error from server (Forbidden): pods is forbidden' >&2
      exit 1
      ;;
  esac
fi
EOF
chmod +x "$TEMP_DIR/bin/helm" "$TEMP_DIR/bin/kubectl"
printf 'export DEFAULT_RUNNERSET_INSTALLATION_NAME=runner\nexport DEFAULT_RUNNERS_NAMESPACE=runners\nexport DEFAULT_MINIKUBE_PROFILE=other\n' > "$TEMP_DIR/defaults.sh"
# A successful uninstall removes the secret only after Helm succeeds.
MOCK_LOG="$TEMP_DIR/success.log" PATH="$TEMP_DIR/bin:$PATH" FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true \
  bash "$UNDEPLOY" "$TEMP_DIR/defaults.sh" >/dev/null
grep -Fq 'delete secret' "$TEMP_DIR/success.log"
grep -Fq -- 'kubectl --context other' "$TEMP_DIR/success.log"
# Missing namespace is idempotent and never runs Helm or creates a namespace.
MOCK_LOG="$TEMP_DIR/missing-ns.log" PATH="$TEMP_DIR/bin:$PATH" KUBE_MODE=missing-ns FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true \
  bash "$UNDEPLOY" "$TEMP_DIR/defaults.sh" >/dev/null
assert_no_match -Fq 'helm ' "$TEMP_DIR/missing-ns.log"
assert_no_match -Fq 'create configmap' "$TEMP_DIR/missing-ns.log"
assert_no_match -Fq 'delete secret' "$TEMP_DIR/missing-ns.log"
# Unreachable/forbidden namespace lookup fails closed before Helm or deletion.
if MOCK_LOG="$TEMP_DIR/ns-error.log" PATH="$TEMP_DIR/bin:$PATH" KUBE_MODE=ns-error FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true \
  bash "$UNDEPLOY" "$TEMP_DIR/defaults.sh" >/dev/null 2>&1; then
  echo "undeploy ignored a namespace lookup error" >&2
  exit 1
fi
assert_no_match -Fq 'helm ' "$TEMP_DIR/ns-error.log"
# Missing releases are ignored, while real failures preserve exit status and release the lock.
MOCK_LOG="$TEMP_DIR/absent.log" PATH="$TEMP_DIR/bin:$PATH" HELM_MODE=absent FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true \
  bash "$UNDEPLOY" "$TEMP_DIR/defaults.sh" >/dev/null
grep -Fq -- '--ignore-not-found' "$TEMP_DIR/absent.log"
err_status=0
MOCK_LOG="$TEMP_DIR/error.log" PATH="$TEMP_DIR/bin:$PATH" HELM_MODE=error FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true \
  bash "$UNDEPLOY" "$TEMP_DIR/defaults.sh" >/dev/null 2>&1 || err_status=$?
if [[ "$err_status" -ne 7 ]]; then
  echo "undeploy failed with status $err_status instead of preserving Helm exit 7" >&2
  exit 1
fi
assert_no_match -Fq 'delete secret' "$TEMP_DIR/error.log"
grep -Fq 'delete configmap arc-tool-maintenance-lock' "$TEMP_DIR/error.log"
if MOCK_LOG="$TEMP_DIR/mixed.log" PATH="$TEMP_DIR/bin:$PATH" HELM_MODE=mixed FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true \
  bash "$UNDEPLOY" "$TEMP_DIR/defaults.sh" >/dev/null 2>&1; then
  echo "undeploy accepted a mixed Helm error" >&2
  exit 1
fi
assert_no_match -Fq 'delete secret' "$TEMP_DIR/mixed.log"
if MOCK_LOG="$TEMP_DIR/multiline.log" PATH="$TEMP_DIR/bin:$PATH" HELM_MODE=multiline FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true \
  bash "$UNDEPLOY" "$TEMP_DIR/defaults.sh" >/dev/null 2>&1; then
  echo "undeploy accepted a multiline Helm error" >&2
  exit 1
fi
assert_no_match -Fq 'delete secret' "$TEMP_DIR/multiline.log"
# A held runner lock refuses undeploy before Helm or deletion commands.
if MOCK_LOG="$TEMP_DIR/runner-lock.log" PATH="$TEMP_DIR/bin:$PATH" KUBE_MODE=runner-lock-held \
  FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true bash "$UNDEPLOY" "$TEMP_DIR/defaults.sh" >/dev/null 2>&1; then
  echo "undeploy ignored a held runner lock" >&2
  exit 1
fi
assert_no_match -Fq 'helm ' "$TEMP_DIR/runner-lock.log"
assert_no_match -Fq 'delete secret' "$TEMP_DIR/runner-lock.log"
# Tool setup refuses an installed scale set or active pod before touching the PVC/debug pod,
# tolerates an absent ARC CRD on first deploy, and fails closed on inaccessible state.
for fail_mode in scale-set runner-pod permission scale-set-error pod-permission ns-error; do
  if (cd "$ROOT_DIR" && MOCK_LOG="$TEMP_DIR/setup-$fail_mode.log" KUBE_MODE="$fail_mode" \
    PATH="$TEMP_DIR/bin:$PATH" DEFAULT_MINIKUBE_PROFILE=other \
    bash scripts/arc/setup-qtile-tools.sh) >/dev/null 2>&1; then
    echo "tool setup accepted mode $fail_mode" >&2
    exit 1
  fi
  assert_no_match -Fq ' apply ' "$TEMP_DIR/setup-$fail_mode.log"
done
(cd "$ROOT_DIR" && MOCK_LOG="$TEMP_DIR/setup-no-crd.log" KUBE_MODE=no-crd \
  PATH="$TEMP_DIR/bin:$PATH" DEFAULT_MINIKUBE_PROFILE=other \
  bash scripts/arc/setup-qtile-tools.sh) >/dev/null 2>&1
grep -Fq ' apply ' "$TEMP_DIR/setup-no-crd.log"
# Make's repeat path executes ensure-qtile-tools.sh directly, skips mutation for an
# installed set, tolerates an absent ARC CRD on fresh setup, and fails closed on errors.
[[ -x "$ROOT_DIR/scripts/arc/ensure-qtile-tools.sh" ]]
(cd "$ROOT_DIR" && MOCK_LOG="$TEMP_DIR/repeat.log" KUBE_MODE=scale-set \
  PATH="$TEMP_DIR/bin:$PATH" DEFAULT_MINIKUBE_PROFILE=other \
  ./scripts/arc/ensure-qtile-tools.sh) >/dev/null 2>&1
assert_no_match -Fq ' apply ' "$TEMP_DIR/repeat.log"
(cd "$ROOT_DIR" && MOCK_LOG="$TEMP_DIR/first.log" KUBE_MODE=no-crd \
  PATH="$TEMP_DIR/bin:$PATH" DEFAULT_MINIKUBE_PROFILE=other \
  ./scripts/arc/ensure-qtile-tools.sh) >/dev/null 2>&1
grep -Fq ' apply ' "$TEMP_DIR/first.log"
(cd "$ROOT_DIR" && MOCK_LOG="$TEMP_DIR/removed-set.log" KUBE_MODE=scale-set-missing \
  PATH="$TEMP_DIR/bin:$PATH" DEFAULT_MINIKUBE_PROFILE=other \
  ./scripts/arc/ensure-qtile-tools.sh) >/dev/null 2>&1
grep -Fq ' apply ' "$TEMP_DIR/removed-set.log"
for fail_mode in permission scale-set-error ns-error; do
  if (cd "$ROOT_DIR" && MOCK_LOG="$TEMP_DIR/ensure-$fail_mode.log" KUBE_MODE="$fail_mode" \
    PATH="$TEMP_DIR/bin:$PATH" DEFAULT_MINIKUBE_PROFILE=other \
    ./scripts/arc/ensure-qtile-tools.sh) >/dev/null 2>&1; then
    echo "ensure-qtile-tools treated $fail_mode as absent" >&2
    exit 1
  fi
  if grep -Fq 'create configmap' "$TEMP_DIR/ensure-$fail_mode.log"; then
    echo "ensure-qtile-tools attempted setup after $fail_mode" >&2
    exit 1
  fi
done
# Cleanup refuses when its cluster-side lock is already held.
if MOCK_LOG="$TEMP_DIR/cleanup-lock.log" KUBE_MODE=lock-held PATH="$TEMP_DIR/bin:$PATH" \
  bash "$ROOT_DIR/scripts/arc/cleanup-qtile-tools.sh" </dev/null >/dev/null 2>&1; then
  echo "tool cleanup ignored a held maintenance lock" >&2
  exit 1
fi
# Qtile tool cleanup checks namespace state before creating a lock.
MOCK_LOG="$TEMP_DIR/cleanup-missing-ns.log" KUBE_MODE=missing-ns PATH="$TEMP_DIR/bin:$PATH" \
  bash "$ROOT_DIR/scripts/arc/cleanup-qtile-tools.sh" </dev/null >/dev/null
assert_no_match -Fq 'create configmap' "$TEMP_DIR/cleanup-missing-ns.log"
assert_no_match -Fq 'delete ' "$TEMP_DIR/cleanup-missing-ns.log"
assert_no_match -Fq 'get autoscalingrunnerset' "$TEMP_DIR/cleanup-missing-ns.log"
assert_no_match -Fq 'get pods' "$TEMP_DIR/cleanup-missing-ns.log"
if MOCK_LOG="$TEMP_DIR/cleanup-ns-error.log" KUBE_MODE=ns-error PATH="$TEMP_DIR/bin:$PATH" \
  bash "$ROOT_DIR/scripts/arc/cleanup-qtile-tools.sh" </dev/null >/dev/null 2>&1; then
  echo "tool cleanup treated an inaccessible namespace as absent" >&2
  exit 1
fi
assert_no_match -Fq 'create configmap' "$TEMP_DIR/cleanup-ns-error.log"
assert_no_match -Fq 'delete ' "$TEMP_DIR/cleanup-ns-error.log"
printf 'n\n' | MOCK_LOG="$TEMP_DIR/cleanup-normal.log" PATH="$TEMP_DIR/bin:$PATH" \
  bash "$ROOT_DIR/scripts/arc/cleanup-qtile-tools.sh" >/dev/null
grep -Fq 'get ns qtile-runners' "$TEMP_DIR/cleanup-normal.log"
grep -Fq 'create configmap arc-tool-maintenance-lock' "$TEMP_DIR/cleanup-normal.log"
grep -Fq 'delete configmap arc-tool-maintenance-lock' "$TEMP_DIR/cleanup-normal.log"

# Both idle checks accept a missing CRD and still run the active-pod guard.
MOCK_LOG="$TEMP_DIR/cleanup-no-crd.log" KUBE_MODE=no-crd PATH="$TEMP_DIR/bin:$PATH" \
  bash "$ROOT_DIR/scripts/arc/cleanup-qtile-tools.sh" <<<y >/dev/null
[[ $(grep -c 'get pods' "$TEMP_DIR/cleanup-no-crd.log") == 2 ]]
grep -Fq 'delete configmap arc-tool-maintenance-lock' "$TEMP_DIR/cleanup-no-crd.log"
for fail_mode in scale-set-error runner-pod; do
  cleanup_log="$TEMP_DIR/cleanup-$fail_mode.log"
  if MOCK_LOG="$cleanup_log" KUBE_MODE="$fail_mode" PATH="$TEMP_DIR/bin:$PATH" \
    bash "$ROOT_DIR/scripts/arc/cleanup-qtile-tools.sh" <<<y >/dev/null 2>&1; then
    echo "tool cleanup accepted mode $fail_mode" >&2
    exit 1
  fi
  grep -Fq 'delete configmap arc-tool-maintenance-lock' "$cleanup_log"
  if grep -Eq 'exec debug|delete pod' "$cleanup_log"; then
    echo "tool cleanup touched the debug pod after a failed idle check" >&2
    exit 1
  fi
done

# Namespace fallback cleanup preserves the held lock until undeploy's namespace teardown finishes.
LOCK_BIN="$TEMP_DIR/lock-bin"
LOCK_STATE="$TEMP_DIR/lock-state"
LOCK_LOG="$TEMP_DIR/namespace-lock.log"
mkdir -p "$LOCK_BIN" "$LOCK_STATE"
cat > "$LOCK_BIN/kubectl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'kubectl %s\n' "$*" >> "${MOCK_LOG:?}"
state=${LOCK_STATE:?}
if [[ " $* " == *" wait "* && " $* " == *" --ignore-not-found"* ]]; then
  echo "ERROR: kubectl wait does not support --ignore-not-found" >&2; exit 2
fi
if [[ " $* " == *" delete "* && " $* " == *" --all "* && " $* " == *" --field-selector"* ]]; then
  echo "ERROR: kubectl delete rejects --all with --field-selector" >&2; exit 2
fi
case "$*" in
  *"get ns qtile-runners"*"metadata.name"*)
    [[ -e "$state/terminating" ]] && echo "qtile-runners|Terminating" || echo "qtile-runners|Active" ;;
  *"get ns qtile-runners"*"status.phase"*)
    [[ -e "$state/terminating" ]] && echo Terminating || echo Active ;;
  *"get ns qtile-runners"*) [[ -e "$state/deleted" ]] || echo namespace/qtile-runners ;;
  *"create configmap arc-tool-maintenance-lock"*)
    if [[ -e "$state/lock" ]]; then exit 1; fi
    touch "$state/lock"
    ;;
  *"delete ns qtile-runners"*)
    touch "$state/terminating"
    echo 'namespace deletion blocked by finalizer' >&2
    exit 1
    ;;
  *"wait --for=delete ns/qtile-runners"*) touch "$state/deleted" ;;
  *"api-resources"*) printf 'configmaps\n' ;;
  *"get configmaps"*) printf 'configmap/arc-tool-maintenance-lock\nconfigmap/arbitrary\n' ;;
  *"delete configmap --field-selector"*)
    [[ "$*" == *'metadata.name!=arc-tool-maintenance-lock'* ]] || exit 1
    ;;
  *"delete configmap arc-tool-maintenance-lock"*) rm -f "$state/lock" ;;
esac
EOF
chmod +x "$LOCK_BIN/kubectl"
printf 'export DEFAULT_RUNNERSET_INSTALLATION_NAME=qtile\nexport DEFAULT_RUNNERS_NAMESPACE=qtile-runners\nexport DEFAULT_SECRET_NAME=secret\n' > "$TEMP_DIR/lock-defaults.sh"
printf 'y\n' | \
  MOCK_LOG="$LOCK_LOG" LOCK_STATE="$LOCK_STATE" PATH="$LOCK_BIN:$TEMP_DIR/bin:$PATH" \
  FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true bash "$UNDEPLOY" "$TEMP_DIR/lock-defaults.sh" >/dev/null
# The fallback cleans ordinary resources, excludes the lock, and releases it only after namespace teardown.
grep -Fq 'delete all --all --ignore-not-found' "$LOCK_LOG"
grep -Fq 'delete pvc --all --ignore-not-found' "$LOCK_LOG"
grep -Fq 'delete configmap --field-selector metadata.name!=arc-tool-maintenance-lock --ignore-not-found' "$LOCK_LOG"
grep -Fq 'delete secret --all --ignore-not-found' "$LOCK_LOG"
grep -Fq 'delete serviceaccount --all --ignore-not-found' "$LOCK_LOG"
namespace_delete_line=$(grep -n 'delete ns qtile-runners' "$LOCK_LOG" | head -n1 | cut -d: -f1)
lock_release_line=$(grep -n 'delete configmap arc-tool-maintenance-lock' "$LOCK_LOG" | tail -n1 | cut -d: -f1)
[[ "$lock_release_line" -gt "$namespace_delete_line" ]]
# Namespace cleanup can acquire the lock again after the fallback completed and released it.
rm -f "$LOCK_STATE/terminating" "$LOCK_STATE/deleted"
if printf 'n\n' | MOCK_LOG="$TEMP_DIR/namespace-lock-reacquire.log" LOCK_STATE="$LOCK_STATE" \
  PATH="$LOCK_BIN:$TEMP_DIR/bin:$PATH" bash "$ROOT_DIR/scripts/minikube/cleanup-ns.sh" qtile-runners >/dev/null; then
  echo "cleanup-ns must exit non-zero on cancellation" >&2
  exit 1
fi

grep -Fq 'create configmap arc-tool-maintenance-lock' "$TEMP_DIR/namespace-lock-reacquire.log"
grep -Fq 'delete configmap arc-tool-maintenance-lock' "$TEMP_DIR/namespace-lock-reacquire.log"

# Execute each runner init command against a private copy of a minimal prepared tree.
# This verifies job mutations stay private rather than merely checking YAML text.
TOOL_BIN="$TEMP_DIR/tool-bin"
mkdir -p "$TOOL_BIN"
cat > "$TOOL_BIN/chown" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$TOOL_BIN/sudo" <<'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
chmod +x "$TOOL_BIN/chown" "$TOOL_BIN/sudo"
extract_init() {
  python3 - "$1" "$2" "$3" "$4" <<'PY'
import sys
import yaml

values, script_path, source, target = sys.argv[1:]
data = yaml.safe_load(open(values, encoding="utf-8"))
inits = data["template"]["spec"]["initContainers"]
script = next(c for c in inits if c["name"] == "prepare-tool-cache")["args"][0]
script = script.replace("/opt/shared-toolcache", source)
script = script.replace("/opt/hostedtoolcache", target)
open(script_path, "w", encoding="utf-8").write(script)
PY
}
run_private_tool_init() {
  local values=$1 source=$2 target=$3 script="$TEMP_DIR/tool-init.sh"
  extract_init "$values" "$script" "$source" "$target"
  PATH="$TOOL_BIN:$PATH" bash "$script"
}
for values in "$ROOT_DIR/runners/base/values.runner-set.yaml" \
  "$ROOT_DIR/runners/qtile/values.runner-set.yaml"; do
  source_tree="$TEMP_DIR/source-$(basename "$(dirname "$values")")"
  private_tree="$TEMP_DIR/private-$(basename "$(dirname "$values")")"
  rm -rf "$source_tree" "$private_tree"
  mkdir -p "$source_tree/cargo/bin" \
    "$source_tree/rustup/toolchains/stable-1.0/bin" "$source_tree/uv/bin" \
    "$private_tree"
  printf 'rustup source\n' > "$source_tree/cargo/bin/rustup"
  ln -s rustup "$source_tree/cargo/bin/cargo"
  ln -s rustup "$source_tree/cargo/bin/rustc"
  printf 'toolchain source\n' > "$source_tree/rustup/toolchains/stable-1.0/bin/rustc"
  ln -s stable-1.0 "$source_tree/rustup/toolchains/stable"
  printf 'settings source\n' > "$source_tree/rustup/settings.toml"
  printf 'uv source\n' > "$source_tree/uv/bin/uv"
  chmod +x "$source_tree/cargo/bin/rustup" "$source_tree/uv/bin/uv"
  chmod -R a-w "$source_tree"
  source_hash=$(sha256sum "$source_tree/cargo/bin/rustup" \
    "$source_tree/rustup/toolchains/stable-1.0/bin/rustc" \
    "$source_tree/uv/bin/uv")
  run_private_tool_init "$values" "$source_tree" "$private_tree"
  [[ -L "$private_tree/cargo/bin/rustc" ]]
  [[ "$(readlink "$private_tree/cargo/bin/rustc")" == rustup ]]
  [[ -L "$private_tree/rustup/toolchains/stable" ]]
  [[ -x "$private_tree/uv/bin/uv" ]]
  [[ -w "$private_tree/cargo/bin/rustup" ]]
  printf 'private toolchain mutation\n' > "$private_tree/rustup/toolchains/stable/bin/rustc"
  rm "$private_tree/cargo/bin/cargo"
  printf 'private lock\n' > "$private_tree/.rustup-toolchain.lock"
  mkdir -p "$private_tree/cargo/registry" "$private_tree/uv-cache"
  printf 'private cache\n' > "$private_tree/cargo/registry/index"
  [[ "$source_hash" == "$(sha256sum "$source_tree/cargo/bin/rustup" \
    "$source_tree/rustup/toolchains/stable-1.0/bin/rustc" \
    "$source_tree/uv/bin/uv")" ]]
  python3 - "$source_tree" "$private_tree" <<'PY'
import os
import pathlib
import sys

source, private = map(pathlib.Path, sys.argv[1:])
for path in private.rglob("*"):
    if path.is_symlink() and os.path.realpath(path).startswith(str(source) + os.sep):
        raise SystemExit(f"private tool symlink points at source: {path}")
PY
  chmod -R u+w "$source_tree" "$private_tree"
  rm -rf "$source_tree" "$private_tree"
  mkdir -p "$source_tree" "$private_tree"
  run_private_tool_init "$values" "$source_tree" "$private_tree"
  [[ -d "$private_tree/cargo/bin" && -d "$private_tree/rustup/toolchains" ]]
  [[ -d "$private_tree/uv/bin" && -d "$private_tree/uv-cache" ]]
done

# Exercise the real Make dependency graph in an isolated fixture. .env selects
# staging while the ambient environment selects another profile; every shimmed
# boundary must still receive staging.
MAKE_FIXTURE="$TEMP_DIR/make-fixture"
MAKE_BIN="$TEMP_DIR/make-bin"
MAKE_LOG="$TEMP_DIR/make.log"
mkdir -p "$MAKE_FIXTURE/scripts/minikube" "$MAKE_FIXTURE/scripts/arc" \
  "$MAKE_FIXTURE/runners/qtile" "$MAKE_BIN"
cp "$ROOT_DIR/Makefile" "$MAKE_FIXTURE/Makefile"
cp "$ROOT_DIR/scripts/arc/ensure-qtile-tools.sh" "$MAKE_FIXTURE/scripts/arc/ensure-qtile-tools.sh"
mkdir -p "$MAKE_FIXTURE/scripts/lib"
cp "$ROOT_DIR/scripts/lib/"*.sh "$MAKE_FIXTURE/scripts/lib/"
printf 'DEFAULT_MINIKUBE_PROFILE=staging\n' > "$MAKE_FIXTURE/.env"
printf 'export DEFAULT_MINIKUBE_PROFILE="${DEFAULT_MINIKUBE_PROFILE:-prod}"\n' \
  > "$MAKE_FIXTURE/runners/qtile/defaults.sh"
cat > "$MAKE_BIN/minikube" <<EOF
#!/usr/bin/env bash
printf 'minikube:%s:%s\\n' "\$*" "\${DEFAULT_MINIKUBE_PROFILE:-unset}" >> "$MAKE_LOG"
if [[ "\${1:-}" == status ]]; then echo Stopped; fi
EOF
cat > "$MAKE_BIN/kubectl" <<EOF
#!/usr/bin/env bash
printf 'kubectl:%s:%s\\n' "\$*" "\${DEFAULT_MINIKUBE_PROFILE:-unset}" >> "$MAKE_LOG"
EOF
cat > "$MAKE_BIN/helm" <<EOF
#!/usr/bin/env bash
printf 'helm:%s:%s\\n' "\$*" "\${DEFAULT_MINIKUBE_PROFILE:-unset}" >> "$MAKE_LOG"
EOF
cat > "$MAKE_FIXTURE/scripts/minikube/label-runner-nodes.py" <<EOF
#!/usr/bin/env bash
printf 'label:%s:%s\\n' "\$1" "\${DEFAULT_MINIKUBE_PROFILE:-unset}" >> "$MAKE_LOG"
EOF
cat > "$MAKE_FIXTURE/scripts/minikube/harden-ssh.sh" <<EOF
#!/usr/bin/env bash
printf 'harden:%s\\n' "\${DEFAULT_MINIKUBE_PROFILE:-unset}" >> "$MAKE_LOG"
EOF
cat > "$MAKE_FIXTURE/scripts/arc/setup-qtile-tools.sh" <<EOF
#!/usr/bin/env bash
source "$MAKE_FIXTURE/scripts/lib/load-config.sh"
load_project_config "$MAKE_FIXTURE"
printf 'setup:%s\\n' "\${DEFAULT_MINIKUBE_PROFILE:-unset}" >> "$MAKE_LOG"
kubectl --context "\${DEFAULT_MINIKUBE_PROFILE}" get ns
EOF
cat > "$MAKE_FIXTURE/scripts/minikube/deploy.sh" <<EOF
#!/usr/bin/env bash
source "$MAKE_FIXTURE/scripts/lib/load-config.sh"
load_project_config "$MAKE_FIXTURE"
source "\$1"
printf 'deploy:%s\\n' "\${DEFAULT_MINIKUBE_PROFILE:-unset}" >> "$MAKE_LOG"
helm --kube-context "\${DEFAULT_MINIKUBE_PROFILE}" upgrade --install
EOF
cat > "$MAKE_FIXTURE/scripts/arc/cleanup-qtile-tools.sh" <<EOF
#!/usr/bin/env bash
source "$MAKE_FIXTURE/scripts/lib/load-config.sh"
load_project_config "$MAKE_FIXTURE"
ctx="\${KUBE_CONTEXT:-\${DEFAULT_MINIKUBE_PROFILE:-unset}}"
printf 'cleanup:%s\\n' "\$ctx" >> "$MAKE_LOG"
kubectl --context "\$ctx" get ns
EOF
chmod +x "$MAKE_BIN"/* "$MAKE_FIXTURE/scripts"/{minikube,arc}/*.sh "$MAKE_FIXTURE/scripts/minikube/label-runner-nodes.py"
DEFAULT_MINIKUBE_PROFILE=other PATH="$MAKE_BIN:$PATH" MAKE_LOG="$MAKE_LOG" \
  make --no-print-directory -s -C "$MAKE_FIXTURE" \
  DEFAULTS=runners/qtile/defaults.sh deploy-qtile cleanup-qtile-tools >/dev/null
assert_no_match -Fq ':other' "$MAKE_LOG"
grep -Fq -- '--keep-context' "$MAKE_LOG"
for boundary in minikube kubectl helm label harden setup deploy cleanup; do
  grep -Eq "^${boundary}:.*:staging$|^${boundary}:staging$" "$MAKE_LOG"
done
: > "$MAKE_LOG"
DEFAULT_MINIKUBE_PROFILE=ambient PATH="$MAKE_BIN:$PATH" MAKE_LOG="$MAKE_LOG" \
  make --no-print-directory -s -C "$MAKE_FIXTURE" \
  DEFAULTS=runners/qtile/defaults.sh DEFAULT_MINIKUBE_PROFILE=explicit \
  deploy-qtile cleanup-qtile-tools >/dev/null
assert_no_match -Fq ':staging' "$MAKE_LOG"
assert_no_match -Fq ':ambient' "$MAKE_LOG"
for boundary in minikube kubectl helm label harden setup deploy cleanup; do
  grep -Eq "^${boundary}:.*:explicit$|^${boundary}:explicit$" "$MAKE_LOG"
done

help_output=$(make --no-print-directory -C "$ROOT_DIR" help)
grep -Fq 'test-audit' <<<"$help_output"

# Direct entrypoints use the .env profile when unset and respect explicit
# environment overrides without touching the real project config.
DIRECT_FIXTURE="$TEMP_DIR/direct-fixture"
DIRECT_BIN="$TEMP_DIR/direct-bin"
DIRECT_LOG="$TEMP_DIR/direct.log"
mkdir -p "$DIRECT_FIXTURE/scripts/arc" "$DIRECT_FIXTURE/scripts/minikube" \
  "$DIRECT_FIXTURE/scripts/cluster" "$DIRECT_FIXTURE/scripts/lib" \
  "$DIRECT_FIXTURE/runners/qtile/manifests" "$DIRECT_FIXTURE/tests/cluster" "$DIRECT_BIN"
cp "$ROOT_DIR/scripts/lib/"*.sh "$DIRECT_FIXTURE/scripts/lib/"
for script in setup-qtile-tools cleanup-qtile-tools; do
  cp "$ROOT_DIR/scripts/arc/$script.sh" "$DIRECT_FIXTURE/scripts/arc/$script.sh"
done
for script in undeploy cleanup-ns harden-ssh; do
  cp "$ROOT_DIR/scripts/minikube/$script.sh" "$DIRECT_FIXTURE/scripts/minikube/$script.sh"
done
for script in undeploy cleanup-ns; do
  cp "$ROOT_DIR/scripts/cluster/$script.sh" "$DIRECT_FIXTURE/scripts/cluster/$script.sh"
done
cp "$ROOT_DIR/scripts/minikube/common.py" "$DIRECT_FIXTURE/scripts/minikube/common.py"
cp "$ROOT_DIR/scripts/minikube/label-runner-nodes.py" "$DIRECT_FIXTURE/scripts/minikube/label-runner-nodes.py"
cp "$ROOT_DIR/tests/cluster/verify_health.sh" "$DIRECT_FIXTURE/tests/cluster/verify_health.sh"
cp "$ROOT_DIR/runners/qtile/defaults.sh" "$DIRECT_FIXTURE/runners/qtile/defaults.sh"
cp "$ROOT_DIR/runners/qtile/manifests/tool-cache-pvc.yaml" "$DIRECT_FIXTURE/runners/qtile/manifests/tool-cache-pvc.yaml"
printf 'DEFAULT_MINIKUBE_PROFILE=staging\n' > "$DIRECT_FIXTURE/.env"
cat > "$DIRECT_FIXTURE/scripts/qtile-defaults.sh" <<'EOF'
export DEFAULT_RUNNERSET_INSTALLATION_NAME=qtile
export DEFAULT_RUNNERS_NAMESPACE=qtile-runners
export DEFAULT_SECRET_NAME=secret
EOF
cat > "$DIRECT_BIN/kubectl" <<EOF
#!/usr/bin/env bash
printf 'kubectl:%s\n' "\$*" >> "$DIRECT_LOG"
case "\$*" in
  *"get ns"*"metadata.name"*) echo 'qtile-runners|Active' ;;
  *"get ns"*) [[ -e "$DIRECT_FIXTURE/.ns-deleted" ]] || echo namespace/qtile-runners ;;
  *"delete ns"*) : > "$DIRECT_FIXTURE/.ns-deleted" ;;
  *"get pvc -n qtile-runners tool-cache-runnerset"*) echo Bound ;;
  *"get pod -n qtile-runners debug"*) echo Running ;;
  *"get pod debug"*) echo pod/debug ;;
  *"get nodes -o json"*) echo '{"items":[{"metadata":{"name":"n1","labels":{"node-role":"worker"}}}]}' ;;
  *"get nodes"*) echo node/n1 ;;
  *"get node/n1"*) echo '{"metadata":{"labels":{"node-role":"worker"}}}' ;;
  *"get pods -n arc-systems"*) echo 'listener-1 Running' ;;
  *"get pods -n qtile-runners debug"*) echo 'debug 1/1 Running' ;;
esac
EOF
cat > "$DIRECT_BIN/helm" <<EOF
#!/usr/bin/env bash
printf 'helm:%s\n' "\$*" >> "$DIRECT_LOG"
EOF
cat > "$DIRECT_BIN/minikube" <<EOF
#!/usr/bin/env bash
printf 'minikube:%s\n' "\$*" >> "$DIRECT_LOG"
EOF
chmod +x "$DIRECT_BIN"/* "$DIRECT_FIXTURE/scripts"/{arc,cluster,minikube}/*.sh "$DIRECT_FIXTURE/scripts/minikube/label-runner-nodes.py" "$DIRECT_FIXTURE/tests/cluster/verify_health.sh"
run_direct_suite() {
  (
    cd "$DIRECT_FIXTURE"
    rm -f "$DIRECT_FIXTURE/.ns-deleted"
    PATH="$DIRECT_BIN:$PATH" bash scripts/arc/setup-qtile-tools.sh >/dev/null
    printf 'y\ny\n' | PATH="$DIRECT_BIN:$PATH" bash scripts/arc/cleanup-qtile-tools.sh >/dev/null
    FORCE_UNDEPLOY=true FORCE_DELETE_NAMESPACE=true PATH="$DIRECT_BIN:$PATH" \
      bash scripts/minikube/undeploy.sh scripts/qtile-defaults.sh >/dev/null
    printf 'y\n' | PATH="$DIRECT_BIN:$PATH" bash scripts/minikube/cleanup-ns.sh qtile-runners >/dev/null
    PATH="$DIRECT_BIN:$PATH" bash scripts/minikube/harden-ssh.sh >/dev/null
    PATH="$DIRECT_BIN:$PATH" python3 scripts/minikube/label-runner-nodes.py >/dev/null
    PATH="$DIRECT_BIN:$PATH" bash tests/cluster/verify_health.sh >/dev/null
  )
}
(unset DEFAULT_MINIKUBE_PROFILE; run_direct_suite)
assert_no_match -Fq -- 'prod' "$DIRECT_LOG"
grep -Fq -- '--context staging' "$DIRECT_LOG"
grep -Fq -- '--kube-context staging' "$DIRECT_LOG"
grep -Fq -- '-p staging' "$DIRECT_LOG"

: > "$DIRECT_LOG"
DEFAULT_MINIKUBE_PROFILE=explicit run_direct_suite
assert_no_match -Fq -- 'staging' "$DIRECT_LOG"
grep -Fq -- '--context explicit' "$DIRECT_LOG"
grep -Fq -- '--kube-context explicit' "$DIRECT_LOG"
grep -Fq -- '-p explicit' "$DIRECT_LOG"

# Verify a normal deploy never runs host sudo/systemctl commands.
DEPLOY_FIXTURE="$TEMP_DIR/deploy-fixture"
DEPLOY_BIN="$TEMP_DIR/deploy-bin"
DEPLOY_LOG="$TEMP_DIR/deploy.log"
mkdir -p "$DEPLOY_FIXTURE/scripts/minikube" "$DEPLOY_FIXTURE/scripts/lib" \
  "$DEPLOY_FIXTURE/runners/base/manifests" "$DEPLOY_BIN"
cp "$ROOT_DIR/scripts/minikube/deploy.sh" "$DEPLOY_FIXTURE/scripts/minikube/deploy.sh"
cp "$ROOT_DIR/scripts/minikube/common.py" "$DEPLOY_FIXTURE/scripts/minikube/common.py"
cp "$ROOT_DIR/scripts/minikube/label-runner-nodes.py" "$DEPLOY_FIXTURE/scripts/minikube/label-runner-nodes.py"
cp "$ROOT_DIR/scripts/lib/"*.sh "$DEPLOY_FIXTURE/scripts/lib/"
cp "$ROOT_DIR/runners/base/values.runner-set.yaml" "$DEPLOY_FIXTURE/runners/base/values.runner-set.yaml"
cp "$ROOT_DIR/runners/base/manifests/vpa-runners.yaml" "$DEPLOY_FIXTURE/runners/base/manifests/vpa-runners.yaml"
printf 'export MIN_NODES=2\nexport MINIKUBE_CNI=calico\nexport DEFAULT_RUNNERSET_INSTALLATION_NAME=default-set\nexport DEFAULT_RUNNERS_NAMESPACE=base-runners\nexport DEFAULT_SECRET_NAME=secret\nexport DEFAULT_OVERRIDES_PATH=./runners/base/values.runner-set.yaml\n' \
  > "$DEPLOY_FIXTURE/runners/default-defaults.sh"
cat > "$DEPLOY_BIN/sudo" <<EOF
#!/usr/bin/env bash
printf 'sudo:%s\n' "\$*" >> "$DEPLOY_LOG"
EOF
cat > "$DEPLOY_BIN/systemctl" <<EOF
#!/usr/bin/env bash
printf 'systemctl:%s\n' "\$*" >> "$DEPLOY_LOG"
exit 0
EOF
cat > "$DEPLOY_BIN/minikube" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  node\ list*) printf 'node1\nnode2\n' ;;
  ssh*) printf 'default via 192.0.2.1 dev eth0\n' ;;
  *) exit 1 ;;
esac
EOF
cat > "$DEPLOY_BIN/git" <<EOF
#!/usr/bin/env bash
printf 'git:%s\n' "\$*" >> "$DEPLOY_LOG"
exit 1
EOF
cat > "$DEPLOY_BIN/envsubst" <<'EOF'
#!/usr/bin/env bash
cat
EOF
cat > "$DEPLOY_BIN/kubectl" <<EOF
#!/usr/bin/env bash
printf 'kubectl:%s\n' "\$*" >> "$DEPLOY_LOG"
if [[ "\$*" == *"apply "*"-f -"* ]]; then cat >/dev/null; fi
case "\$*" in
  *"get nodes -o json"*) echo '{"items":[{"metadata":{"name":"n1","labels":{"node-role":"worker"}}}]}' ;;
  *"get nodes"*) echo node/n1 ;;
  *"get node/n1"*) echo '{"metadata":{"labels":{"node-role":"worker"}}}' ;;
  *"get daemonset"*) printf 'calico\n'; awk 'BEGIN {for (i=0;i<100000;i++) print "other-daemonset"}' ;;
  *"get configmap coredns"*) printf 'prefetch 10\n'; awk 'BEGIN {for (i=0;i<100000;i++) print "other-setting"}' ;;
esac
EOF
cat > "$DEPLOY_BIN/helm" <<EOF
#!/usr/bin/env bash
printf 'helm:%s\n' "\$*" >> "$DEPLOY_LOG"
if [[ "\$*" == *"--password-stdin"* ]]; then cat >/dev/null; fi
case "\$*" in
  *"plugin list"*) echo 'diff 3.15.1'; awk 'BEGIN {for (i=0;i<100000;i++) print "other-plugin"}' ;;
  *"status arc "*) exit 0 ;;
  *"diff upgrade arc "*) exit 0 ;;
  *"status "*) exit 1 ;;
esac
EOF
chmod +x "$DEPLOY_BIN"/* "$DEPLOY_FIXTURE/scripts/minikube"/*.sh "$DEPLOY_FIXTURE/scripts/minikube/label-runner-nodes.py"
(
  cd "$DEPLOY_FIXTURE"
  : > "$DEPLOY_LOG"
  DEFAULT_MINIKUBE_PROFILE=staging GITHUB_TOKEN=dummy-token PATH="$DEPLOY_BIN:$PATH" \
    bash scripts/minikube/deploy.sh runners/default-defaults.sh <<< $'\n\n\n\n\n\n\n\n' >"$TEMP_DIR/deploy-output"
  assert_no_match -Fq 'sudo:' "$DEPLOY_LOG"
  assert_no_match -Fq 'systemctl:' "$DEPLOY_LOG"
  grep -Fq 'diff upgrade arc ' "$DEPLOY_LOG"
  grep -Fxq "Cluster 'staging' reachable." "$TEMP_DIR/deploy-output"
  grep -Fq 'CoreDNS already configured' "$TEMP_DIR/deploy-output"
  if grep -Fq 'WARNING: CNI daemonset' "$TEMP_DIR/deploy-output"; then
    echo "deploy failed to detect a running CNI" >&2
    exit 1
  fi
)

# A matching host status must be accepted even when extra status output
# exceeds the pipe buffer. Stop after the first monitoring poll.
cat > "$DEPLOY_BIN/minikube" <<'EOF'
#!/usr/bin/env bash
set -e
[[ "$1" == status ]] || exit 7
echo status >> "$STATUS_LOG"
echo 'host: Running'
awk 'BEGIN {for (i=0;i<100000;i++) print "other-status"}'
echo complete >> "$STATUS_LOG"
# Minikube may report another stopped component through its exit code.
exit 1
EOF
cat > "$DEPLOY_BIN/sleep" <<'EOF'
#!/usr/bin/env bash
[[ $(grep -c "^status$" "$STATUS_LOG") -eq 1 ]]
EOF
chmod +x "$DEPLOY_BIN/sleep"
STATUS_LOG="$TEMP_DIR/status.log" PATH="$DEPLOY_BIN:$PATH" \
  bash "$ROOT_DIR/scripts/minikube/start.sh" "$ROOT_DIR/runners/qtile/defaults.sh" >/dev/null
[[ $(grep -c "^complete$" "$TEMP_DIR/status.log") -eq 2 ]]

echo "Audit finding regressions passed."

# minikube ssh forwards stdin; without </dev/null an endless stdin (for example
# `yes "" | make deploy-*`) never reaches EOF and the script hangs.
grep -Fq "' </dev/null ||" "$ROOT_DIR/scripts/minikube/harden-ssh.sh"
grep -Fq 'default 2>/dev/null </dev/null' "$ROOT_DIR/scripts/minikube/deploy.sh"

# Docker passes every ARG in scope to each later RUN, so a new value rebuilds
# them all. No RUN may sit between a qtile ARG and the first RUN that uses it.
python3 - "$ROOT_DIR/images/qtile/Dockerfile" <<'PY'
import re
import sys

text = open(sys.argv[1], encoding="utf-8").read()
text = re.sub(r"(?m)^\s*#.*\n", "", text).replace("\\\n", " ")
stage = text[re.search(r"(?m)^FROM ", text).start():].splitlines()
for index, line in enumerate(stage):
    declared = re.match(r"ARG (\w+)", line)
    if not declared:
        continue
    for later in stage[index + 1:]:
        if later.startswith("RUN "):
            if "${%s}" % declared[1] not in later:
                sys.exit(f"ARG {declared[1]} is declared before a RUN that does not use it")
            break
PY
