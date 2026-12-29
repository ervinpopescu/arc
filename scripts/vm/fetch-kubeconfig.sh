#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)

# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/load-config.sh"
load_project_config "$REPO_ROOT"

VM_IP="${VM_IP:-192.168.40.10}"
VM_SSH_USER="${VM_SSH_USER:-arc}"
VM_SSH_PORT="${VM_SSH_PORT:-22}"
KUBE_CONTEXT="${KUBE_CONTEXT:-k3s-prod}"
K3S_API_PORT="${K3S_API_PORT:-6443}"
K3S_REMOTE_KUBECONFIG="${K3S_REMOTE_KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
KUBECONFIG_OUT="${KUBECONFIG_OUT:-$HOME/.kube/${KUBE_CONTEXT}.yaml}"
KUBECONFIG_TARGET="${KUBECONFIG_TARGET:-$HOME/.kube/config}"
SSH_IDENTITY_FILE="${SSH_IDENTITY_FILE:-}"
SSH_STRICT_HOST_KEY_CHECKING="${SSH_STRICT_HOST_KEY_CHECKING:-accept-new}"
SSH_KNOWN_HOSTS_FILE="${SSH_KNOWN_HOSTS_FILE:-}"
SSH_CONNECT_TIMEOUT="${SSH_CONNECT_TIMEOUT:-10}"

usage() {
  cat <<EOF
Usage: $(basename "$0")

Fetch /etc/rancher/k3s/k3s.yaml from the k3s VM over SSH, rewrite its server
endpoint and context names to KUBE_CONTEXT (default: k3s-prod), write a 0600
standalone kubeconfig, and merge into ~/.kube/config without changing the
active current-context.

Key environment variables (override via env or .env):
  VM_IP (192.168.40.10), VM_SSH_USER (arc), VM_SSH_PORT (22),
  KUBE_CONTEXT (k3s-prod), K3S_API_PORT (6443),
  KUBECONFIG_OUT (\$HOME/.kube/<context>.yaml),
  KUBECONFIG_TARGET (\$HOME/.kube/config),
  SSH_IDENTITY_FILE, SSH_KNOWN_HOSTS_FILE.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

die() {
  echo "ERROR: $*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command '$1'."
}

validate_ipv4() {
  local name=$1 val=$2
  local o1 o2 o3 o4
  [[ "$val" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || die "$name is not a valid IPv4 address: $val"
  o1=${BASH_REMATCH[1]}
  o2=${BASH_REMATCH[2]}
  o3=${BASH_REMATCH[3]}
  o4=${BASH_REMATCH[4]}
  for octet in "$o1" "$o2" "$o3" "$o4"; do
    (( 10#$octet <= 255 )) || die "$name octet out of range: $val"
  done
}

validate_port() {
  local name=$1 val=$2
  [[ "$val" =~ ^[0-9]+$ ]] || die "$name must be an integer: $val"
  (( val >= 1 && val <= 65535 )) || die "$name must be between 1 and 65535: $val"
}

validate_ipv4 "VM_IP" "$VM_IP"
[[ "$VM_SSH_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "VM_SSH_USER has invalid value: $VM_SSH_USER"
validate_port "VM_SSH_PORT" "$VM_SSH_PORT"
validate_port "K3S_API_PORT" "$K3S_API_PORT"
[[ "$KUBE_CONTEXT" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]] || die "KUBE_CONTEXT has invalid value: $KUBE_CONTEXT"
[[ "$K3S_REMOTE_KUBECONFIG" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "K3S_REMOTE_KUBECONFIG has invalid path: $K3S_REMOTE_KUBECONFIG"
[[ "$SSH_CONNECT_TIMEOUT" =~ ^[0-9]+$ && "$SSH_CONNECT_TIMEOUT" -ge 1 && "$SSH_CONNECT_TIMEOUT" -le 300 ]] || die "SSH_CONNECT_TIMEOUT must be 1..300: $SSH_CONNECT_TIMEOUT"
case "$SSH_STRICT_HOST_KEY_CHECKING" in
  yes|accept-new|no) ;;
  *) die "SSH_STRICT_HOST_KEY_CHECKING must be yes, accept-new, or no: $SSH_STRICT_HOST_KEY_CHECKING" ;;
esac
if [[ -n "$SSH_IDENTITY_FILE" && ! -r "$SSH_IDENTITY_FILE" ]]; then
  die "SSH_IDENTITY_FILE is not readable: $SSH_IDENTITY_FILE"
fi

require_cmd ssh
require_cmd kubectl
require_cmd python3

TARGET_LOCK_FILE=$(python3 - "$KUBECONFIG_OUT" "$KUBECONFIG_TARGET" <<'PY'
import os
import sys

out_real = os.path.realpath(os.path.abspath(sys.argv[1]))
target_real = os.path.realpath(os.path.abspath(sys.argv[2]))
if out_real == target_real:
    sys.exit("KUBECONFIG_OUT and KUBECONFIG_TARGET must be different paths.")
print(os.path.join(os.path.dirname(target_real), f".{os.path.basename(target_real)}.lock"))
PY
)

SERVER_URL="https://${VM_IP}:${K3S_API_PORT}"

umask 077
mkdir -p "$(dirname "$KUBECONFIG_OUT")" "$(dirname "$KUBECONFIG_TARGET")" "$(dirname "$TARGET_LOCK_FILE")"
tmp_dir=$(mktemp -d)
standalone_tmp=$(mktemp "$(dirname "$KUBECONFIG_OUT")/.k3s-standalone.XXXXXX")
merged_tmp=$(mktemp "$(dirname "$KUBECONFIG_TARGET")/.k3s-merged.XXXXXX")
# Keep the target snapshot beside KUBECONFIG_TARGET so relative certificate paths resolve cleanly.
target_snapshot=$(mktemp "$(dirname "$KUBECONFIG_TARGET")/.k3s-target-snapshot.XXXXXX")
cleanup() {
  rm -rf "$tmp_dir"
  rm -f "$standalone_tmp" "$merged_tmp" "$target_snapshot"
}
trap cleanup EXIT

raw_file="$tmp_dir/raw-k3s.yaml"
standalone_json="$tmp_dir/standalone.json"
target_json="$tmp_dir/target.json"
merged_json="$tmp_dir/merged.json"

ssh_args=(
  -o BatchMode=yes
  -o "ConnectTimeout=${SSH_CONNECT_TIMEOUT}"
  -o "StrictHostKeyChecking=${SSH_STRICT_HOST_KEY_CHECKING}"
  -p "$VM_SSH_PORT"
)
if [[ -n "$SSH_IDENTITY_FILE" ]]; then
  ssh_args+=(-i "$SSH_IDENTITY_FILE")
fi
if [[ -n "$SSH_KNOWN_HOSTS_FILE" ]]; then
  ssh_args+=(-o "UserKnownHostsFile=${SSH_KNOWN_HOSTS_FILE}")
fi

echo "Fetching k3s kubeconfig from ${VM_SSH_USER}@${VM_IP}:${K3S_REMOTE_KUBECONFIG}..."
ssh "${ssh_args[@]}" "${VM_SSH_USER}@${VM_IP}" -- sudo cat "$K3S_REMOTE_KUBECONFIG" </dev/null > "$raw_file"

[[ -s "$raw_file" ]] || die "Fetched kubeconfig is empty."

python3 - "$raw_file" "$standalone_tmp" "$SERVER_URL" "$KUBE_CONTEXT" <<'PY'
import json
import pathlib
import re
import sys

src = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
dst_path = pathlib.Path(sys.argv[2])
server_url = sys.argv[3]
context_name = sys.argv[4]
quoted_context = json.dumps(context_name)

if not re.search(r"(?m)^apiVersion:\s*v1\s*$", src) or not re.search(r"(?m)^kind:\s*Config\s*$", src):
    sys.exit("Fetched file does not look like a Kubernetes v1 Config kubeconfig.")

lines = src.splitlines()
out = []
server_replaced = False
for line in lines:
    m_server = re.match(r"^(\s*server:\s*)https://(?:127\.0\.0\.1|localhost|\[::1\]):[0-9]+\s*$", line)
    if m_server:
        out.append(f"{m_server.group(1)}{server_url}")
        server_replaced = True
        continue
    m_default = re.match(r"^(\s*(?:-\s+)?(?:name|cluster|user|current-context):\s*)['\"]?default['\"]?\s*$", line)
    if m_default:
        out.append(f"{m_default.group(1)}{quoted_context}")
        continue
    out.append(line)

if not server_replaced:
    sys.exit("Expected local k3s server endpoint (https://127.0.0.1:<port>) was not found in fetched kubeconfig.")

rendered = "\n".join(out) + "\n"
if re.search(r"https://(?:127\.0\.0\.1|localhost|\[::1\]):", rendered):
    sys.exit("Localhost server endpoint remained after rewriting kubeconfig.")

dst_path.write_text(rendered, encoding="utf-8")
PY

chmod 0600 "$standalone_tmp"

# Validate standalone kubeconfig with kubectl BEFORE modifying either output file.
kubectl --kubeconfig "$standalone_tmp" config view --raw -o json > "$standalone_json"
python3 - "$standalone_json" "$KUBE_CONTEXT" "$SERVER_URL" <<'PY'
import json
import pathlib
import sys

cfg = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
ctx_name, server_url = sys.argv[2], sys.argv[3]

clusters = {c["name"]: c["cluster"] for c in (cfg.get("clusters") or [])}
users = {u["name"]: u["user"] for u in (cfg.get("users") or [])}
contexts = {c["name"]: c["context"] for c in (cfg.get("contexts") or [])}

if list(clusters.keys()) != [ctx_name] or clusters[ctx_name].get("server") != server_url:
    sys.exit(f"Standalone kubeconfig cluster validation failed for '{ctx_name}' -> '{server_url}'.")
if list(users.keys()) != [ctx_name]:
    sys.exit(f"Standalone kubeconfig user validation failed for '{ctx_name}'.")
if list(contexts.keys()) != [ctx_name] or contexts[ctx_name].get("cluster") != ctx_name or contexts[ctx_name].get("user") != ctx_name:
    sys.exit(f"Standalone kubeconfig context validation failed for '{ctx_name}'.")
PY

# Serialize concurrent updates to KUBECONFIG_TARGET and read a single snapshot
# under an exclusive flock so collision checks and merge operate on identical bytes.
: >> "$TARGET_LOCK_FILE"
exec 9>>"$TARGET_LOCK_FILE"
python3 - <<'PY'
import fcntl
fcntl.flock(9, fcntl.LOCK_EX)
PY

target_existed=$(python3 - "$KUBECONFIG_TARGET" "$target_snapshot" <<'PY'
import os
import pathlib
import sys

target = pathlib.Path(sys.argv[1])
snapshot = pathlib.Path(sys.argv[2])
if not target.exists():
    print("0")
    sys.exit(0)
snapshot.write_bytes(target.read_bytes())
os.chmod(snapshot, 0o600)
print("1")
PY
)

prev_context=""
if [[ "$target_existed" == "1" && -s "$target_snapshot" ]]; then
  kubectl --kubeconfig "$target_snapshot" config view --raw -o json > "$target_json"
  prev_context=$(python3 - "$target_json" "$KUBE_CONTEXT" "$SERVER_URL" <<'PY'
import json
import pathlib
import sys

cfg = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
ctx_name, server_url = sys.argv[2], sys.argv[3]

clusters = {c["name"]: c.get("cluster") or {} for c in (cfg.get("clusters") or [])}
users = {u["name"]: u.get("user") or {} for u in (cfg.get("users") or [])}
contexts = {c["name"]: c.get("context") or {} for c in (cfg.get("contexts") or [])}

# Reject collisions with unrelated clusters/users/contexts so merging cannot
# silently redirect another context (including the active current-context).
existing_cluster = clusters.get(ctx_name)
same_endpoint = existing_cluster is not None and existing_cluster.get("server") == server_url

if existing_cluster is not None and not same_endpoint:
    sys.exit(
        f"Refusing merge: target kubeconfig already defines cluster '{ctx_name}' "
        f"pointing to '{existing_cluster.get('server')}' instead of '{server_url}'."
    )

for other_name, other_ctx in contexts.items():
    if other_name == ctx_name:
        continue
    if other_ctx.get("cluster") == ctx_name or other_ctx.get("user") == ctx_name:
        sys.exit(
            f"Refusing merge: existing context '{other_name}' references cluster/user '{ctx_name}'."
        )

if ctx_name in contexts:
    existing_ctx = contexts[ctx_name]
    if existing_ctx.get("cluster") != ctx_name or existing_ctx.get("user") != ctx_name or not same_endpoint:
        sys.exit(
            f"Refusing merge: target kubeconfig already defines context '{ctx_name}' "
            f"bound to cluster='{existing_ctx.get('cluster')}', user='{existing_ctx.get('user')}'."
        )

if ctx_name in users and not same_endpoint:
    sys.exit(
        f"Refusing merge: target kubeconfig already defines unrelated user '{ctx_name}'."
    )

print(cfg.get("current-context") or "")
PY
  )

  # Put the newly fetched kubeconfig first so updated credentials replace stale
  # entries for KUBE_CONTEXT (verified above against target_snapshot), then
  # restore the previous active context.
  KUBECONFIG="${standalone_tmp}:${target_snapshot}" kubectl config view --flatten > "$merged_tmp"
  if [[ -n "$prev_context" ]]; then
    kubectl --kubeconfig "$merged_tmp" config use-context "$prev_context" >/dev/null
  else
    kubectl --kubeconfig "$merged_tmp" config unset current-context >/dev/null
  fi
else
  cp "$standalone_tmp" "$merged_tmp"
  kubectl --kubeconfig "$merged_tmp" config unset current-context >/dev/null
fi

chmod 0600 "$merged_tmp"

# Validate merged kubeconfig BEFORE replacing either target file.
kubectl --kubeconfig "$merged_tmp" config view --raw -o json > "$merged_json"
python3 - "$merged_json" "$KUBE_CONTEXT" "$SERVER_URL" "$prev_context" <<'PY'
import json
import pathlib
import sys

cfg = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
ctx_name, server_url, prev_context = sys.argv[2], sys.argv[3], sys.argv[4]

clusters = {c["name"]: c.get("cluster") or {} for c in (cfg.get("clusters") or [])}
users = {u["name"]: u.get("user") or {} for u in (cfg.get("users") or [])}
contexts = {c["name"]: c.get("context") or {} for c in (cfg.get("contexts") or [])}

if ctx_name not in contexts:
    sys.exit(f"Merged kubeconfig does not contain context '{ctx_name}'.")
if contexts[ctx_name].get("cluster") != ctx_name or contexts[ctx_name].get("user") != ctx_name:
    sys.exit(f"Merged context '{ctx_name}' does not reference cluster/user '{ctx_name}'.")
if clusters.get(ctx_name, {}).get("server") != server_url:
    sys.exit(f"Merged cluster '{ctx_name}' server does not match '{server_url}'.")
if ctx_name not in users:
    sys.exit(f"Merged kubeconfig does not contain user '{ctx_name}'.")
got_current = cfg.get("current-context") or ""
if got_current != prev_context:
    sys.exit(f"Merged current-context changed unexpectedly (expected '{prev_context}', got '{got_current}').")
PY

# Verify no external uncooperative writer modified KUBECONFIG_TARGET between
# snapshot and atomic publish.
python3 - "$KUBECONFIG_TARGET" "$target_snapshot" "$target_existed" "$merged_tmp" "$standalone_tmp" "$KUBECONFIG_OUT" <<'PY'
import os
import pathlib
import sys

target = pathlib.Path(sys.argv[1])
snapshot = pathlib.Path(sys.argv[2])
existed = sys.argv[3] == "1"
merged_tmp = sys.argv[4]
standalone_tmp = sys.argv[5]
kubeconfig_out = sys.argv[6]

now_exists = target.exists()
if existed != now_exists:
    sys.exit("Refusing publish: target kubeconfig changed concurrently during merge.")
if existed and target.read_bytes() != snapshot.read_bytes():
    sys.exit("Refusing publish: target kubeconfig changed concurrently during merge.")

os.replace(standalone_tmp, kubeconfig_out)
os.replace(merged_tmp, target)
PY

echo "Wrote standalone kubeconfig: $KUBECONFIG_OUT (mode 0600)"
echo "Merged context '$KUBE_CONTEXT' into: $KUBECONFIG_TARGET (current-context preserved)"
echo "Verify cluster access: kubectl --context $KUBE_CONTEXT get nodes"
