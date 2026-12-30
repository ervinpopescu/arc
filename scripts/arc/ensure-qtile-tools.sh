#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/load-config.sh"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/k8s-lock.sh"
load_project_config "$SCRIPT_DIR/../.."
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../../runners/qtile/defaults.sh"

KUBE_CONTEXT="${KUBE_CONTEXT:-${DEFAULT_MINIKUBE_PROFILE:-prod}}"
NAMESPACE="${DEFAULT_RUNNERS_NAMESPACE:-qtile-runners}"
RELEASE="${DEFAULT_RUNNERSET_INSTALLATION_NAME:-qtile}"

# A missing namespace or ARC CRD is expected on first deployment. Every other
# read failure is fatal so permissions and connectivity cannot bypass safety.
namespace_state=$(kubectl --context "$KUBE_CONTEXT" get ns "$NAMESPACE" -o name --ignore-not-found 2>&1) || {
  echo "ERROR: cannot verify runner namespace '$NAMESPACE'; refusing tool setup." >&2
  echo "$namespace_state" >&2
  exit 1
}

if [[ -n "$namespace_state" ]]; then
  scale_set_state=""
  scale_set_status=0
  scale_set_state=$(kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" \
    get autoscalingrunnerset "$RELEASE" -o name 2>&1) || scale_set_status=$?
  if [[ "$scale_set_status" -eq 0 && -n "$scale_set_state" ]]; then
    echo "Qtile runner scale set '$RELEASE' is already installed; skipping tool setup."
    exit 0
  fi
  if [[ "$scale_set_status" -ne 0 ]]; then
    if ! arc_runner_api_missing "$scale_set_state" &&
      [[ "$scale_set_state" != "Error from server (NotFound):"* ]]; then
      echo "ERROR: cannot verify qtile runner scale set; refusing tool setup." >&2
      echo "$scale_set_state" >&2
      exit "$scale_set_status"
    fi
  fi
fi

KUBE_CONTEXT="$KUBE_CONTEXT" exec "$SCRIPT_DIR/setup-qtile-tools.sh"
