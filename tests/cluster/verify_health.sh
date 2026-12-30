#!/bin/bash
set -eo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../../scripts/lib/load-config.sh"
load_project_config "$SCRIPT_DIR/../.."

KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"
kubectl() { command kubectl --context "$KUBE_CONTEXT" "$@"; }

echo " Verifying cluster health..."

# Check ARC Controller
echo "Checking ARC Controller..."
kubectl get pods -n arc-systems -l app.kubernetes.io/name=gha-rs-controller | grep Running >/dev/null || (echo " ARC Controller not running" && exit 1)

# Check Runner Listener Pods
echo "Checking Runner Listener pods..."
if ! listeners=$(kubectl get pods -n arc-systems -l app.kubernetes.io/component=runner-scale-set-listener --no-headers -o custom-columns=NAME:.metadata.name,STATUS:.status.phase); then
  echo " Failed to query runner listener pods in arc-systems" >&2
  exit 1
fi
if [[ -z "$listeners" ]]; then
  echo " No runner listener pods found in arc-systems" && exit 1
fi
while read -r name status; do
  if [[ "$status" != "Running" ]]; then
    echo " Runner listener '$name' is not Running (status: $status)" && exit 1
  fi
done <<<"$listeners"

# Check scale set ID alignment
echo "Checking scale set ID consistency..."
if ! runner_sets=$(kubectl get autoscalingrunnerset -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{"\n"}{end}'); then
  echo " Failed to list AutoscalingRunnerSets" >&2
  exit 1
fi
while IFS= read -r rs; do
  [[ -n "$rs" ]] || continue
  ns="${rs%%/*}"
  name="${rs##*/}"
  if ! expected_id=$(kubectl get autoscalingrunnerset -n "$ns" "$name" -o jsonpath='{.metadata.annotations.runner-scale-set-id}'); then
    echo " Failed to query AutoscalingRunnerSet $ns/$name" >&2
    exit 1
  fi
  if [[ -n "$expected_id" ]]; then
    if ! ephemeral_ids=$(kubectl get ephemeralrunnerset -n "$ns" -o jsonpath='{range .items[*]}{.spec.ephemeralRunnerSpec.runnerScaleSetId}{"\n"}{end}'); then
      echo " Failed to query EphemeralRunnerSet in namespace $ns" >&2
      exit 1
    fi
    ephemeral_id=${ephemeral_ids%%$'\n'*}
    if [[ -n "$ephemeral_id" && "$ephemeral_id" != "$expected_id" ]]; then
      echo " Desync detected in $ns/$name: AutoscalingRunnerSet ID=$expected_id but EphemeralRunnerSet ID=$ephemeral_id"
      echo "       To fix: kubectl --context \"$KUBE_CONTEXT\" delete ephemeralrunnerset -n $ns -l app.kubernetes.io/name=$name"
      exit 1
    fi
  fi
done <<<"$runner_sets"

# Check Qtile Tools (PVC & optional Debug Pod)
echo "Checking Qtile tools..."
pvc_phase=$(kubectl get pvc -n qtile-runners tool-cache-runnerset -o jsonpath='{.status.phase}') || {
  echo " tool-cache PVC not found"
  exit 1
}
if [[ "$pvc_phase" != "Bound" ]]; then
  echo " tool-cache PVC is not Bound (phase: ${pvc_phase:-unknown})"
  exit 1
fi

debug_phase=$(kubectl get pod -n qtile-runners debug --ignore-not-found -o jsonpath='{.status.phase}') || {
  echo " failed to query debug pod"
  exit 1
}
if [[ -n "$debug_phase" ]]; then
  if [[ "$debug_phase" != "Running" ]]; then
    echo " debug pod not running (phase: $debug_phase)"
    exit 1
  fi
  # Test PVC write access when the maintenance debug pod is present
  echo "Testing PVC write access..."
  kubectl -n qtile-runners exec debug -- bash -c "touch /opt/hostedtoolcache/.health-check && rm /opt/hostedtoolcache/.health-check" || {
    echo " PVC write access failed"
    exit 1
  }
else
  echo " debug pod absent; skipping PVC write test (PVC is Bound)."
fi

echo " Cluster health verified."
