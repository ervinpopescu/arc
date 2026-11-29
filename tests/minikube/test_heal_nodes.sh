#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
mkdir -p "$tmpdir/bin" "$tmpdir/runtime"
export XDG_RUNTIME_DIR="$tmpdir/runtime"
export HEAL_LOG="$tmpdir/log"
export SCENARIO=healthy
export PATH="$tmpdir/bin:$PATH"
unset DRY_RUN
printf '' > "$HEAL_LOG"

cat > "$tmpdir/bin/minikube" <<'MOCK'
#!/bin/bash
set -euo pipefail
printf 'minikube-home:%s\n' "${MINIKUBE_HOME:-unset}" >> "$HEAL_LOG"
printf 'minikube:%s\n' "$*" >> "$HEAL_LOG"
if [[ "$1" == status ]]; then
  status_attempt=$(grep -c '^minikube:status ' "$HEAL_LOG")
  if [[ "$SCENARIO" == stopped ]]; then
    echo 'host: Stopped'
  else
    echo 'host: Running'
  fi
  if [[ "$SCENARIO" == status-error ]]; then
    echo 'ssh: handshake failed: connection reset by peer' >&2
    exit 1
  fi
  if [[ "$SCENARIO" == status-transient && "$status_attempt" == 1 ]]; then
    echo 'ssh: handshake failed: connection reset by peer' >&2
    exit 1
  fi
  exit 0
fi
if [[ "$1" == node && "$2" == list ]]; then
  if [[ "$SCENARIO" == node-list-error ]]; then
    printf 'prod\t192.168.39.1\n'
    exit 1
  fi
  if [[ "${SLOW_LIST:-0}" == 1 ]]; then
    printf 'node-list-started\n' >> "$HEAL_LOG"
    printf 'prod\t192.168.39.1\n'
    /bin/sleep 4
    printf 'node-list-completed\n' >> "$HEAL_LOG"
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
  echo "ssh:$node:$remote_command" >> "$HEAL_LOG"
  if [[ "$SCENARIO" == unreachable && "$node" == prod-m02 ]]; then
    exit 1
  fi
  if [[ "$SCENARIO" == unreachable-after-restart && "$node" == prod-m02 && -f "$HEAL_LOG.restarted.prod-m02" && "$remote_command" == true ]]; then
    exit 1
  fi
  if [[ "$remote_command" == true ]]; then
    exit 0
  elif [[ "$remote_command" == *'ip -4 route show default'* ]]; then
    if [[ "$node" == prod || "$SCENARIO" == healthy || "$SCENARIO" == status-transient || "$SCENARIO" == unreachable || "$SCENARIO" == stuck || -f "$HEAL_LOG.fixed.$node" ]]; then
      echo 'default via 192.168.122.1 dev eth1'
    fi
  elif [[ "$remote_command" == *'systemctl restart systemd-networkd'* ]]; then
    echo "restart:$node" >> "$HEAL_LOG"
    touch "$HEAL_LOG.restarted.$node"
    [[ "$SCENARIO" == heal || "$SCENARIO" == calico || "$SCENARIO" == calico-delete-error || "$SCENARIO" == api-outage-calico-delete || "$SCENARIO" == unreachable-after-restart ]] && touch "$HEAL_LOG.fixed.$node"
  else
    echo "Unexpected remote command: $remote_command" >&2
    exit 1
  fi
  exit 0
fi
echo "Unexpected minikube command: $*" >&2
exit 1
MOCK

cat > "$tmpdir/bin/kubectl" <<'MOCK'
#!/bin/bash
set -euo pipefail
printf 'kubectl:%s\n' "$*" >> "$HEAL_LOG"
[[ "$SCENARIO" == stopped ]] && { echo 'kubectl called while stopped' >&2; exit 1; }
[[ "$SCENARIO" == kubectl-error ]] && exit 1
case " $* " in
  *'version '* )
    [[ "$SCENARIO" == api-outage-calico-delete ]] && exit 1
    exit 0
    ;;
  *'delete pod -n kube-system calico-prod-m02'*)
    [[ "$SCENARIO" == calico-delete-error || "$SCENARIO" == api-outage-calico-delete ]] && exit 1
    exit 0
    ;;
  *'get pods -n kube-system '*'-o json'*)
    if [[ "$SCENARIO" == calico || "$SCENARIO" == calico-delete-error || "$SCENARIO" == api-outage-calico-delete ]]; then
      printf '{"items":[{"metadata":{"name":"calico-prod-m02"},"status":{"conditions":[]}}]}\n'
    else
      printf '{"items":[]}\n'
    fi
    ;;
  *'get pods -A -o json'*)
    if [[ "$SCENARIO" == stuck ]]; then
      printf '{"items":[{"metadata":{"namespace":"qtile-runners","name":"qtile-listener","uid":"pod-uid","creationTimestamp":"2020-01-01T00:00:00.123Z"},"spec":{"nodeName":"prod-m02"},"status":{"phase":"Pending","containerStatuses":[{"state":{"waiting":{"reason":"ContainerCreating"}}}]}}]}\n'
    else
      printf '{"items":[]}\n'
    fi
    ;;
  *'get events -A -o json'*)
    if [[ "$SCENARIO" == stuck ]]; then
      printf '{"items":[{"involvedObject":{"uid":"pod-uid"},"reason":"FailedCreatePodSandBox"}]}\n'
    else
      printf '{"items":[]}\n'
    fi
    ;;
  *) echo "Unexpected kubectl command: $*" >&2; exit 1 ;;
esac
MOCK
cat > "$tmpdir/bin/timeout" <<'MOCK'
#!/bin/bash
set -euo pipefail
printf 'timeout:%s\n' "$*" >> "$HEAL_LOG"
exec /usr/bin/timeout "$@"
MOCK
cat > "$tmpdir/bin/sleep" <<'MOCK'
#!/bin/bash
exit 0
MOCK
chmod +x "$tmpdir/bin/minikube" "$tmpdir/bin/kubectl" "$tmpdir/bin/timeout" "$tmpdir/bin/sleep"

run_heal() {
  bash "$repo_root/scripts/minikube/heal-nodes.sh" "$repo_root/runners/qtile/defaults.sh"
}
reset_case() {
  : > "$HEAL_LOG"
  rm -f "$HEAL_LOG.fixed."* "$HEAL_LOG.restarted."*
}

# The timers run without MINIKUBE_HOME; the script must default it like start.sh and keep an explicit value.
env -u MINIKUBE_HOME XDG_DATA_HOME="$tmpdir/xdg-data" bash "$repo_root/scripts/minikube/heal-nodes.sh" "$repo_root/runners/qtile/defaults.sh" >/dev/null
grep -qxF "minikube-home:$tmpdir/xdg-data/minikube" "$HEAL_LOG" || { echo 'Heal must default MINIKUBE_HOME to the XDG data dir when unset.' >&2; exit 1; }

reset_case
MINIKUBE_HOME="$tmpdir/custom-minikube" bash "$repo_root/scripts/minikube/heal-nodes.sh" "$repo_root/runners/qtile/defaults.sh" >/dev/null
grep -qxF "minikube-home:$tmpdir/custom-minikube" "$HEAL_LOG" || { echo 'Heal must keep a pre-set MINIKUBE_HOME.' >&2; exit 1; }

reset_case
export SCENARIO=healthy
run_heal
if grep -q '^restart:' "$HEAL_LOG"; then
  echo "Healthy nodes must not be restarted." >&2
  exit 1
fi

reset_case
export SCENARIO=unreachable
output=$(run_heal)
if grep -q '^restart:' "$HEAL_LOG" || ! grep -q 'Node prod-m02 unreachable, skipping\.' <<<"$output"; then
  echo "An unreachable node must be skipped without a restart." >&2
  exit 1
fi

reset_case
export SCENARIO=stopped
run_heal
if grep -q '^ssh:' "$HEAL_LOG" || grep -q '^kubectl:' "$HEAL_LOG"; then
  echo "Stopped cluster must not trigger SSH or kubectl calls." >&2
  exit 1
fi

reset_case
export SCENARIO=status-transient
run_heal
[[ $(grep -c '^minikube:status -p prod$' "$HEAL_LOG") -eq 2 ]]
[[ $(grep -c '^minikube:node list -p prod$' "$HEAL_LOG") -eq 1 ]]
[[ $(grep -c '^ssh:prod:true$' "$HEAL_LOG") -eq 1 ]]

reset_case
export SCENARIO=status-error
run_output=$(run_heal 2>&1)
grep -F "Could not determine Minikube profile 'prod' status (exit 1); skipping node healing." <<<"$run_output" >/dev/null
[[ $(grep -c '^minikube:status -p prod$' "$HEAL_LOG") -eq 3 ]]
if grep -qE '^(minikube:node|ssh|kubectl):' "$HEAL_LOG"; then
  echo "Repeated failed Minikube status observations must stop after three attempts and skip all node and Kubernetes operations." >&2
  exit 1
fi

reset_case
export SCENARIO=node-list-error
run_output=$(run_heal 2>&1)
grep -F "Could not list nodes for Minikube profile 'prod' (exit 1); skipping node healing." <<<"$run_output" >/dev/null
if grep -q '^ssh:' "$HEAL_LOG"; then
  echo "A failed node-list observation must discard partial nodes." >&2
  exit 1
fi

reset_case
export SCENARIO=heal
run_heal
[[ $(grep -c '^restart:prod-m02$' "$HEAL_LOG") -eq 1 ]]
[[ $(grep -c '^ssh:prod-m02:true$' "$HEAL_LOG") -eq 2 ]]
[[ $(grep -c '^ssh:prod-m02:ip -4 route show default$' "$HEAL_LOG") -eq 2 ]]
if grep -q '^restart:prod$' "$HEAL_LOG"; then
  echo "Healthy control-plane node must not be restarted." >&2
  exit 1
fi

reset_case
export SCENARIO=broken
retry_start=$(date +%s)
if NETWORK_VERIFY_TIMEOUT_SECONDS=1 run_heal; then
  echo "An unrestored route must fail." >&2
  exit 1
fi
retry_elapsed=$(( $(date +%s) - retry_start ))
(( retry_elapsed < 3 ))
[[ $(grep -c '^restart:prod-m02$' "$HEAL_LOG") -eq 1 ]]
if grep -qE '^kubectl:.*(delete|apply|patch)' "$HEAL_LOG"; then
  echo "Unsuccessful repair must not mutate Kubernetes resources." >&2
  exit 1
fi

reset_case
export SCENARIO=unreachable-after-restart
run_heal
[[ $(grep -c '^restart:prod-m02$' "$HEAL_LOG") -eq 1 ]]

reset_case
export SCENARIO=calico
run_heal
[[ $(grep -c '^kubectl:--context prod delete pod -n kube-system calico-prod-m02$' "$HEAL_LOG") -eq 1 ]]

reset_case
export SCENARIO=calico-delete-error
if run_heal; then
  echo "A Calico deletion failure with a reachable API must fail." >&2
  exit 1
fi
[[ $(grep -c '^kubectl:--context prod delete pod -n kube-system calico-prod-m02$' "$HEAL_LOG") -eq 1 ]]
[[ $(grep -c '^kubectl:--context prod version --request-timeout=30s$' "$HEAL_LOG") -eq 1 ]]
[[ $(grep -c '^timeout:30s kubectl --context prod version --request-timeout=30s$' "$HEAL_LOG") -eq 1 ]]

reset_case
export SCENARIO=api-outage-calico-delete
run_output=$(run_heal 2>&1)
grep -F 'Kubernetes API is unreachable after Calico pod deletion failed on prod-m02; skipping.' <<<"$run_output" >/dev/null
[[ $(grep -c '^kubectl:--context prod delete pod -n kube-system calico-prod-m02$' "$HEAL_LOG") -eq 1 ]]
[[ $(grep -c '^kubectl:--context prod version --request-timeout=30s$' "$HEAL_LOG") -eq 1 ]]
[[ $(grep -c '^timeout:30s kubectl --context prod version --request-timeout=30s$' "$HEAL_LOG") -eq 1 ]]
delete_line=$(grep -n '^kubectl:--context prod delete pod -n kube-system calico-prod-m02$' "$HEAL_LOG" | cut -d: -f1)
api_check_line=$(grep -n '^kubectl:--context prod version --request-timeout=30s$' "$HEAL_LOG" | cut -d: -f1)
if (( delete_line >= api_check_line )); then
  echo "The API outage check must follow the captured Calico delete attempt." >&2
  exit 1
fi

reset_case
export SCENARIO=healthy SLOW_LIST=1
start=$(date +%s)
run_output=$(MINIKUBE_COMMAND_TIMEOUT=1s run_heal 2>&1)
elapsed=$(( $(date +%s) - start ))
grep -F "Could not list nodes for Minikube profile 'prod' (exit 124); skipping node healing." <<<"$run_output" >/dev/null
(( elapsed < 3 ))
[[ $(grep -c '^node-list-started$' "$HEAL_LOG") -eq 1 ]]
if grep -q '^node-list-completed$' "$HEAL_LOG"; then
  echo "A timed-out node-list observation must terminate the bounded process." >&2
  exit 1
fi
if grep -q '^ssh:' "$HEAL_LOG"; then
  echo "A timed-out node-list observation must discard partial nodes." >&2
  exit 1
fi
unset SLOW_LIST

reset_case
export SCENARIO=stuck
run_output=$(run_heal)
[[ $(grep -c '^WARNING: pod qtile-runners/qtile-listener on prod-m02 has FailedCreatePodSandBox events and is over 15 minutes old\.$' <<<"$run_output") -eq 1 ]]

reset_case
export SCENARIO=broken
run_output=$(DRY_RUN=1 run_heal)
if grep -q '^restart:' "$HEAL_LOG" || grep -qE '^kubectl:.*(delete|apply|patch)' "$HEAL_LOG"; then
  echo "DRY_RUN restarted networkd or mutated Kubernetes for a missing default route." >&2
  exit 1
fi
grep -qF 'DRY_RUN: would restart systemd-networkd on prod-m02.' <<<"$run_output" || { echo 'DRY_RUN must report the skipped networkd restart.' >&2; exit 1; }

# Calico is only checked after a repaired route, so DRY_RUN stops at the networkd step here.
reset_case
export SCENARIO=calico
DRY_RUN=1 run_heal
if grep -q '^restart:' "$HEAL_LOG" || grep -qE '^kubectl:.*(delete|apply|patch)' "$HEAL_LOG"; then
  echo "DRY_RUN deleted a non-Ready Calico pod." >&2
  exit 1
fi

reset_case
export SCENARIO=stuck
run_output=$(DRY_RUN=1 run_heal)
if grep -q '^restart:' "$HEAL_LOG" || grep -qE '^kubectl:.*(delete|apply|patch)' "$HEAL_LOG"; then
  echo "DRY_RUN mutated Kubernetes or restarted networkd for stuck ContainerCreating pods." >&2
  exit 1
fi
grep -qF 'WARNING: pod qtile-runners/qtile-listener on prod-m02 has FailedCreatePodSandBox events and is over 15 minutes old.' <<<"$run_output" || { echo 'DRY_RUN must still report stuck pods.' >&2; exit 1; }

reset_case
export SCENARIO=calico
DRY_RUN=0 run_heal
[[ $(grep -c '^kubectl:--context prod delete pod -n kube-system calico-prod-m02$' "$HEAL_LOG") -eq 1 ]]

reset_case
export SCENARIO=healthy SLOW_LIST=1
run_heal &
first_pid=$!
for _ in {1..30}; do
  [[ -e "$XDG_RUNTIME_DIR/minikube-heal-prod.lock" ]] && break
  sleep 0.1
done
start=$(date +%s)
run_heal
elapsed=$(( $(date +%s) - start ))
wait "$first_pid"
(( elapsed < 2 ))
echo "Minikube node healing tests passed."
