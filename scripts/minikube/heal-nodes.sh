#!/bin/bash
set -euo pipefail

DEFAULTS="${1:-$(dirname "$0")/../../runners/qtile/defaults.sh}"
# shellcheck source=/dev/null
source "$DEFAULTS"

export MINIKUBE_HOME="${MINIKUBE_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/minikube}"

PROFILE="${DEFAULT_MINIKUBE_PROFILE:-prod}"
LOCK_DIR="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}"
exec 9>"$LOCK_DIR/minikube-heal-${PROFILE}.lock"
if ! flock -n 9; then
  exit 0
fi

DRY_RUN="${DRY_RUN:-0}"
MINIKUBE_COMMAND_TIMEOUT="${MINIKUBE_COMMAND_TIMEOUT:-30s}"
KUBECTL_COMMAND_TIMEOUT="${KUBECTL_COMMAND_TIMEOUT:-30s}"
NETWORK_VERIFY_TIMEOUT_SECONDS="${NETWORK_VERIFY_TIMEOUT_SECONDS:-60}"
status_output=""
status_result=0
for attempt in {1..3}; do
  if status_output=$(timeout "$MINIKUBE_COMMAND_TIMEOUT" minikube status -p "$PROFILE" 2>/dev/null); then
    status_result=0
    break
  else
    status_result=$?
  fi
  (( attempt == 3 )) || sleep 1
done
if (( status_result != 0 )); then
  echo "Could not determine Minikube profile '$PROFILE' status (exit $status_result); skipping node healing."
  exit 0
fi
if ! grep -q 'host: Running' <<<"$status_output"; then
  echo "Minikube profile '$PROFILE' is not running; skipping node healing."
  exit 0
fi

nodes=""
if nodes=$(timeout "$MINIKUBE_COMMAND_TIMEOUT" minikube node list -p "$PROFILE" 2>/dev/null | awk 'NF { print $1 }'); then
  :
else
  node_list_result=$?
  nodes=""
  echo "Could not list nodes for Minikube profile '$PROFILE' (exit $node_list_result); skipping node healing."
fi

has_reachable_node() {
  timeout 15s minikube ssh -p "$PROFILE" -n "$1" -- true >/dev/null 2>&1
}

has_default_route() {
  local routes
  if ! routes=$(timeout 15s minikube ssh -p "$PROFILE" -n "$1" -- 'ip -4 route show default' 2>/dev/null); then
    return 2
  fi
  [[ -n "$routes" ]]
}

restart_networkd() {
  timeout 20s minikube ssh -p "$PROFILE" -n "$1" -- sudo systemctl restart systemd-networkd
}

api_reachable() {
  timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" version \
    --request-timeout="$KUBECTL_COMMAND_TIMEOUT" >/dev/null 2>&1
}

status=0
for node in $nodes; do
  if ! has_reachable_node "$node"; then
    echo "Node $node unreachable, skipping."
    continue
  fi
  if has_default_route "$node"; then
    continue
  else
    route_check=$?
  fi
  if (( route_check == 2 )); then
    echo "Node $node became unreachable while checking its default route, skipping."
    continue
  fi

  echo "Node $node has no IPv4 default route."
  if [[ "$DRY_RUN" == 1 ]]; then
    echo "DRY_RUN: would restart systemd-networkd on $node."
    continue
  fi

  if ! restart_networkd "$node"; then
    echo "ERROR: systemd-networkd restart failed on $node." >&2
    status=1
    continue
  fi

  route_restored=0
  node_unreachable=0
  verify_until=$((SECONDS + NETWORK_VERIFY_TIMEOUT_SECONDS))
  while (( SECONDS < verify_until )); do
    if ! has_reachable_node "$node"; then
      echo "Node $node became unreachable during network verification, skipping."
      node_unreachable=1
      break
    fi
    if has_default_route "$node"; then
      route_restored=1
      break
    else
      route_check=$?
    fi
    if (( route_check == 2 )); then
      echo "Node $node became unreachable during network verification, skipping."
      node_unreachable=1
      break
    fi
    (( SECONDS >= verify_until )) || sleep 5
  done
  (( node_unreachable )) && continue
  if (( ! route_restored )); then
    echo "ERROR: IPv4 default route was not restored on $node." >&2
    status=1
    continue
  fi
  echo "IPv4 default route restored on $node."

  calico_pods=""
  if ! calico_pods=$(timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" get pods -n kube-system \
    -l k8s-app=calico-node --field-selector "spec.nodeName=$node" -o json 2>/dev/null); then
    echo "Could not inspect calico-node on $node; skipping Calico restart."
    continue
  fi
  calico_rows=""
  if ! calico_rows=$(jq -r '.items[] | [.metadata.name, (([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) > 0)] | @tsv' <<<"$calico_pods"); then
    echo "Could not parse calico-node data on $node; healer failed." >&2
    status=1
    continue
  fi
  while IFS=$'\t' read -r pod ready; do
    [[ -z "$pod" || "$ready" == true ]] && continue
    echo "Calico pod $pod on $node is not Ready."
    if [[ "$DRY_RUN" == 1 ]]; then
      echo "DRY_RUN: would delete Calico pod $pod on $node to restart it."
      continue
    fi
    echo "Deleting Calico pod $pod on $node to restart it immediately."
    if ! timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" delete pod -n kube-system "$pod"; then
      if api_reachable; then
        echo "ERROR: could not delete Calico pod $pod on $node." >&2
        status=1
      else
        echo "WARNING: Kubernetes API is unreachable after Calico pod deletion failed on $node; skipping." >&2
      fi
    fi
  done <<<"$calico_rows"
done

# Report stuck pods with sandbox failures but never delete workload pods.
pods_json=""
events_json=""
if ! pods_json=$(timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" get pods -A -o json 2>/dev/null); then
  echo "Could not list pods from Minikube profile '$PROFILE'; skipping sandbox warnings."
elif ! events_json=$(timeout "$KUBECTL_COMMAND_TIMEOUT" kubectl --context "$PROFILE" get events -A -o json 2>/dev/null); then
  echo "Could not list events from Minikube profile '$PROFILE'; skipping sandbox warnings."
else
  sandbox_event_uids=""
  pending_pods=""
  if ! sandbox_event_uids=$(jq -r '.items[] | select(.reason == "FailedCreatePodSandBox") | .involvedObject.uid' <<<"$events_json"); then
    echo "Could not parse cluster events; healer failed." >&2
    status=1
  elif ! pending_pods=$(jq -r '
    .items[] | select(.status.phase == "Pending")
      | select(any(.status.containerStatuses[]?; .state.waiting.reason == "ContainerCreating") or
               any(.status.initContainerStatuses[]?; .state.waiting.reason == "ContainerCreating"))
      | [.metadata.namespace, .metadata.name, .spec.nodeName, (.metadata.creationTimestamp | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601), .metadata.uid] | @tsv
  ' <<<"$pods_json"); then
    echo "Could not parse pod data; healer failed." >&2
    status=1
  else
    now=$(date +%s)
    while IFS=$'\t' read -r namespace pod node created uid; do
      [[ -z "$pod" ]] && continue
      age=$((now - created))
      (( age <= 900 )) && continue
      if grep -Fqx -- "$uid" <<<"$sandbox_event_uids"; then
        echo "WARNING: pod $namespace/$pod on $node has FailedCreatePodSandBox events and is over 15 minutes old."
      fi
    done <<<"$pending_pods"
  fi
fi

exit "$status"
