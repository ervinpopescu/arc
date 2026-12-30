#!/bin/bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

FAKE_BIN="$TEMP_DIR/bin"
mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/helm" <<'EOF'
#!/bin/bash
set -euo pipefail

printf '%s\n' "$*" >> "$HELM_LOG"

case "${1:-}" in
    pull)
        shift
        destination=
        while (($#)); do
            if [[ "$1" == "-d" ]]; then
                destination=$2
                shift 2
            else
                shift
            fi
        done
        mkdir -p "$destination/gha-runner-scale-set"
        ;;
    lint)
        if [[ "${LINT_MODE:-failure}" == "warning" ]]; then
            echo "warning: cannot overwrite table with non table for githubConfigSecret"
            exit 0
        fi
        echo "warning: cannot overwrite table with non table for githubConfigSecret"
        echo "Error: invalid values"
        exit 1
        ;;
    template)
        ;;
    *)
        echo "unexpected helm command" >&2
        exit 2
        ;;
esac
EOF
chmod +x "$FAKE_BIN/helm"

run_lint() {
    local mode=$1
    local output=$2
    HELM_LOG="$TEMP_DIR/helm.log" LINT_MODE="$mode" PATH="$FAKE_BIN:$PATH" "$ROOT_DIR/tests/manifests/lint.sh" >"$output" 2>&1
}

failure_output="$TEMP_DIR/failure-output"
if run_lint failure "$failure_output"; then
    cat "$failure_output"
    echo "lint wrapper accepted a Helm failure" >&2
    exit 1
fi
if grep -q "cannot overwrite table with non table for githubConfigSecret" "$failure_output"; then
    cat "$failure_output"
    echo "known Helm warning was not filtered" >&2
    exit 1
fi
grep -q "Error: invalid values" "$failure_output"

: > "$TEMP_DIR/helm.log"
warning_output="$TEMP_DIR/warning-output"
if ! run_lint warning "$warning_output"; then
    cat "$warning_output"
    echo "lint wrapper rejected the known warning" >&2
    exit 1
fi
if grep -q "cannot overwrite table with non table for githubConfigSecret" "$warning_output"; then
    cat "$warning_output"
    echo "known Helm warning was not filtered" >&2
    exit 1
fi
grep -q "Manifests passed linting." "$warning_output"

for values in runners/*/values.runner-set.yaml; do
    runner=${values#runners/}
    runner=${runner%%/*}
    grep -Eq "^lint .+ --values $values$" "$TEMP_DIR/helm.log"
    grep -Eq "^template $runner .+ --values $values$" "$TEMP_DIR/helm.log"
done

# Each runner set must chown the work claim to the runner user and mount it in
# the runner container.
fixture="$TEMP_DIR/repo"
assert_values_rejected() {
    local expression=$1 expected=$2 target=${3:-runners/qtile/values.runner-set.yaml} output="$TEMP_DIR/values-output"
    rm -rf "$fixture"
    mkdir -p "$fixture/scripts/cluster" "$fixture/scripts/minikube"
    cp -R "$ROOT_DIR/runners" "$ROOT_DIR/Makefile" "$fixture/"
    cp "$ROOT_DIR/scripts/cluster/deploy.sh" "$fixture/scripts/cluster/"
    cp "$ROOT_DIR/scripts/minikube/deploy.sh" "$fixture/scripts/minikube/"
    sed -i "$expression" "$fixture/$target"
    if (cd "$fixture" && run_lint warning "$output") ||
        ! grep -q "$expected" "$output"; then
        cat "$output"
        echo "lint accepted runner values changed by: $expression" >&2
        exit 1
    fi
}
assert_values_rejected 's/"1001:123", "/"0:0", "/' "Kubernetes hooks require"
assert_values_rejected 's|"/home/runner/_work"\]|"/tmp"]|' "Kubernetes hooks require"
# The runner container's work mount is the one indented under "containers".
assert_values_rejected '/^    containers:/,/^    volumes:/{/- name: work$/,+1d}' "Kubernetes hooks require"
assert_values_rejected '/^    initContainers:/,/^    dnsPolicy:/{/ephemeral-storage: "32Mi"/d}' "must set ephemeral-storage requests"
assert_values_rejected '/^    initContainers:/,/^    dnsPolicy:/{/ephemeral-storage: "128Mi"/d}' "must set ephemeral-storage requests and limits"
assert_values_rejected '/^    containers:/,/^    volumes:/{/ephemeral-storage: "2Gi"/d}' "must set ephemeral-storage requests"
assert_values_rejected '/^    containers:/,/^    volumes:/{/ephemeral-storage: "4608Mi"/d}' "must set ephemeral-storage requests and limits"
assert_values_rejected '/^    volumes:/,/namespaceOverride:/{/sizeLimit:/d}' "must set sizeLimit"
# Light runner sets without a runner ephemeral-storage limit must not set an init-only limit.
for light in infotb job-applier sftp-viewer; do
    assert_values_rejected '/ephemeral-storage: "32Mi"/a\          limits:\n            ephemeral-storage: "128Mi"' \
        "must not set ephemeral-storage limit without a runner limit" \
        "runners/$light/values.runner-set.yaml"
done

# Single-node k3s guards: chart version parity, ReadWriteOnce PVCs, and no node-role selectors.
assert_values_rejected 's/ARC_CHART_VERSION="[^"]*"/ARC_CHART_VERSION="0.99.0"/' \
    "ARC chart version mismatch" \
    "scripts/cluster/deploy.sh"
assert_values_rejected 's/ReadWriteOnce/ReadWriteMany/' \
    "ReadWriteMany is not supported" \
    "runners/qtile/manifests/tool-cache-pvc.yaml"
assert_values_rejected 's/ReadWriteOnce/ReadWriteMany/' \
    "ReadWriteMany is not supported" \
    "runners/base/manifests/tool-cache-pvc.yaml"
assert_values_rejected '/securityContext:/i\    nodeSelector:\n      node-role: worker' \
    "node-role selector is incompatible" \
    "runners/qtile/values.runner-set.yaml"
assert_values_rejected '/serviceAccountName: prometheus/a\      nodeSelector:\n        node-role: system' \
    "node-role selector is incompatible" \
    "runners/base/manifests/prometheus-lite.yaml"
assert_values_rejected '/gha-runner-scale-set-controller/a\  "" "--set nodeSelector.node-role=system"' \
    "node-role selector is incompatible" \
    "scripts/cluster/deploy.sh"

echo "Lint wrapper regression checks passed."
