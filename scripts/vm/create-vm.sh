#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)
TEMPLATES_DIR="$SCRIPT_DIR/templates"

# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/load-config.sh"
load_project_config "$REPO_ROOT"

LIBVIRT_URI="${LIBVIRT_URI:-qemu:///system}"
VM_NAME="${VM_NAME:-arc-k3s}"
VM_INSTANCE_ID="${VM_INSTANCE_ID:-${VM_NAME}-1}"
VM_RAM_MIB="${VM_RAM_MIB:-10240}"
VM_VCPUS="${VM_VCPUS:-4}"
VM_DISK_SIZE_GIB="${VM_DISK_SIZE_GIB:-100}"
VM_STORAGE_ROOT="${VM_STORAGE_ROOT-/mnt/data/vms}"
VM_REQUIRED_MOUNT="${VM_REQUIRED_MOUNT:-}"
VM_QEMU_USER="${VM_QEMU_USER:-}"
LIBVIRT_POOL_NAME="${LIBVIRT_POOL_NAME:-vms}"
VM_NETWORK_NAME="${VM_NETWORK_NAME:-arc-k3s}"
VM_BRIDGE_NAME="${VM_BRIDGE_NAME:-virbr2}"
VM_GATEWAY_IP="${VM_GATEWAY_IP:-192.168.40.1}"
VM_PREFIX_LEN="${VM_PREFIX_LEN:-24}"
VM_NETMASK="${VM_NETMASK:-}"
VM_DHCP_START="${VM_DHCP_START:-192.168.40.100}"
VM_DHCP_END="${VM_DHCP_END:-192.168.40.200}"
VM_IP="${VM_IP:-192.168.40.10}"
VM_MAC="${VM_MAC:-52:54:00:ac:35:01}"
VM_SSH_USER="${VM_SSH_USER:-arc}"
VM_SSH_PUBKEY_FILE="${VM_SSH_PUBKEY_FILE:-}"
VM_SSH_PUBLIC_KEY="${VM_SSH_PUBLIC_KEY:-}"
DEBIAN_IMAGE_BASE_URL="${DEBIAN_IMAGE_BASE_URL:-https://cloud.debian.org/images/cloud/bookworm/latest}"
DEBIAN_IMAGE_FILENAME="${DEBIAN_IMAGE_FILENAME:-debian-12-genericcloud-amd64.qcow2}"
DEBIAN_IMAGE_SHA512="${DEBIAN_IMAGE_SHA512:-}"
K3S_VERSION="${K3S_VERSION:-v1.37.4+k3s1}"

DRY_RUN=false
OUTPUT_DIR=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [--dry-run] [--output-dir DIR]

Provision a persistent Debian 12 KVM/libvirt VM running single-node k3s.

Options:
  --dry-run         Render libvirt XML and cloud-init files without modifying libvirt or disks.
  --output-dir DIR  Directory where rendered templates are written (requires --dry-run or overrides temp dir).
  -h, --help        Show this help message.

Key environment variables (override via env or .env):
  VM_NAME (default: arc-k3s), VM_RAM_MIB (10240), VM_VCPUS (4),
  VM_DISK_SIZE_GIB (100), VM_STORAGE_ROOT (/mnt/data/vms),
  VM_REQUIRED_MOUNT (auto /mnt/data when under /mnt/data),
  VM_NETWORK_NAME (arc-k3s), VM_PREFIX_LEN (24), VM_IP (192.168.40.10),
  VM_SSH_USER (arc), VM_SSH_PUBKEY_FILE or VM_SSH_PUBLIC_KEY,
  K3S_VERSION ($K3S_VERSION).
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --output-dir)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "ERROR: --output-dir requires a directory argument." >&2
        exit 1
      fi
      OUTPUT_DIR="$2"
      shift 2
      ;;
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
  local cmd=$1 pkg_hint=${2:-}
  if ! command -v "$cmd" >/dev/null 2>&1; then
    if [[ -n "$pkg_hint" ]]; then
      die "Missing required command '$cmd' (install package: $pkg_hint)."
    fi
    die "Missing required command '$cmd'."
  fi
}

validate_ident() {
  local name=$1 val=$2
  [[ "$val" =~ ^[a-z0-9][a-z0-9_-]{0,62}$ ]] || die "$name has invalid value: $val"
}

validate_uint() {
  local name=$1 val=$2 min=$3 max=$4
  [[ "$val" =~ ^[0-9]+$ ]] || die "$name must be an integer: $val"
  (( val >= min && val <= max )) || die "$name must be between $min and $max: $val"
}

validate_mac() {
  local name=$1 val=$2
  [[ "$val" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]] || die "$name is not a valid MAC address: $val"
}

validate_and_normalize_network() {
  local derived_netmask
  derived_netmask=$(python3 - "$VM_GATEWAY_IP" "$VM_PREFIX_LEN" "$VM_NETMASK" "$VM_IP" "$VM_DHCP_START" "$VM_DHCP_END" <<'PY'
import ipaddress
import sys

gw_s, prefix_s, netmask_s, vm_ip_s, dhcp_start_s, dhcp_end_s = sys.argv[1:]
try:
    prefix = int(prefix_s)
    if not (8 <= prefix <= 30):
        raise ValueError("VM_PREFIX_LEN must be between 8 and 30")
    gw = ipaddress.IPv4Address(gw_s)
    vm_ip = ipaddress.IPv4Address(vm_ip_s)
    dhcp_start = ipaddress.IPv4Address(dhcp_start_s)
    dhcp_end = ipaddress.IPv4Address(dhcp_end_s)
except ValueError as exc:
    sys.exit(f"Invalid network parameter: {exc}")

net = ipaddress.IPv4Network(f"{gw}/{prefix}", strict=False)
expected_netmask = str(net.netmask)
if netmask_s:
    try:
        mask_net = ipaddress.IPv4Network(f"0.0.0.0/{netmask_s}")
    except ValueError as exc:
        sys.exit(f"Invalid VM_NETMASK '{netmask_s}': {exc}")
    if mask_net.prefixlen != prefix:
        sys.exit(
            f"VM_NETMASK ({netmask_s}, /{mask_net.prefixlen}) disagrees with VM_PREFIX_LEN (/{prefix}, expected {expected_netmask})"
        )

for label, addr in (
    ("VM_GATEWAY_IP", gw),
    ("VM_IP", vm_ip),
    ("VM_DHCP_START", dhcp_start),
    ("VM_DHCP_END", dhcp_end),
):
    if addr not in net or addr in (net.network_address, net.broadcast_address):
        sys.exit(f"{label} ({addr}) is not a valid host address inside {net}")

if vm_ip == gw:
    sys.exit(f"VM_IP ({vm_ip}) must not equal VM_GATEWAY_IP ({gw})")
if dhcp_start > dhcp_end:
    sys.exit(f"VM_DHCP_START ({dhcp_start}) must be <= VM_DHCP_END ({dhcp_end})")
if dhcp_start <= gw <= dhcp_end:
    sys.exit(f"VM_GATEWAY_IP ({gw}) falls inside DHCP range {dhcp_start}-{dhcp_end}")
if dhcp_start <= vm_ip <= dhcp_end:
    sys.exit(f"VM_IP ({vm_ip}) falls inside DHCP range {dhcp_start}-{dhcp_end}")

print(expected_netmask)
PY
  )
  VM_NETMASK="$derived_netmask"
}

normalize_storage_root() {
  local resolve_real=$1
  local normalized
  normalized=$(python3 - "$VM_STORAGE_ROOT" "$resolve_real" <<'PY'
import os
import posixpath
import sys

raw, resolve_real = sys.argv[1], sys.argv[2] == "true"
if not raw or not raw.startswith("/"):
    sys.exit(f"VM_STORAGE_ROOT must be an absolute path: {raw!r}")
if "//" in raw:
    sys.exit(f"VM_STORAGE_ROOT must not contain empty/double-slash segments: {raw!r}")

parts = [p for p in raw.split("/") if p]
if not parts:
    sys.exit(f"VM_STORAGE_ROOT must not resolve to '/': {raw!r}")
if any(p in (".", "..") for p in parts):
    sys.exit(f"VM_STORAGE_ROOT must not contain '.' or '..' segments: {raw!r}")

norm = posixpath.normpath(raw)
if norm in ("/", "//") or not norm.startswith("/"):
    sys.exit(f"VM_STORAGE_ROOT must not resolve to '/': {raw!r}")

if resolve_real:
    real = os.path.realpath(norm)
    if real in ("/", "//"):
        sys.exit(f"VM_STORAGE_ROOT resolves to '/': {raw!r}")
    print(real)
else:
    print(norm)
PY
  )
  [[ "$normalized" != *[\'\"\<\>\&]* ]] || die "VM_STORAGE_ROOT contains unsupported XML characters: $normalized"
  VM_STORAGE_ROOT="$normalized"
}

validate_inputs() {
  validate_ident "VM_NAME" "$VM_NAME"
  validate_ident "VM_INSTANCE_ID" "$VM_INSTANCE_ID"
  validate_ident "LIBVIRT_POOL_NAME" "$LIBVIRT_POOL_NAME"
  validate_ident "VM_NETWORK_NAME" "$VM_NETWORK_NAME"
  validate_ident "VM_BRIDGE_NAME" "$VM_BRIDGE_NAME"
  [[ "$VM_SSH_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "VM_SSH_USER has invalid value: $VM_SSH_USER"

  validate_uint "VM_RAM_MIB" "$VM_RAM_MIB" 512 1048576
  validate_uint "VM_VCPUS" "$VM_VCPUS" 1 128
  validate_uint "VM_DISK_SIZE_GIB" "$VM_DISK_SIZE_GIB" 10 16384
  validate_uint "VM_PREFIX_LEN" "$VM_PREFIX_LEN" 8 30

  validate_mac "VM_MAC" "$VM_MAC"
  VM_MAC=$(printf '%s' "$VM_MAC" | tr '[:upper:]' '[:lower:]')
  validate_and_normalize_network

  [[ "$DEBIAN_IMAGE_FILENAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "DEBIAN_IMAGE_FILENAME has invalid characters: $DEBIAN_IMAGE_FILENAME"
  [[ "$K3S_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+$ ]] || die "K3S_VERSION has invalid format: $K3S_VERSION"
  if [[ -n "$DEBIAN_IMAGE_SHA512" ]]; then
    [[ "$DEBIAN_IMAGE_SHA512" =~ ^[0-9a-fA-F]{128}$ ]] || die "DEBIAN_IMAGE_SHA512 must be a 128-character hex SHA-512 digest."
  fi
}

verify_storage_environment() {
  local required_mount="$VM_REQUIRED_MOUNT"
  local default_mount="${VM_DEFAULT_MOUNT_ROOT:-/mnt/data}"

  python3 - "$VM_STORAGE_ROOT" "$VM_NAME" "$required_mount" "$default_mount" "$VM_QEMU_USER" <<'PY'
import grp
import os
import pathlib
import pwd
import stat
import sys

storage_input = pathlib.Path(sys.argv[1])
vm_name = sys.argv[2]
required_mount = sys.argv[3]
default_mount = sys.argv[4]
requested_qemu_user = sys.argv[5]

if not storage_input.is_dir():
    sys.exit(f"Storage root '{storage_input}' does not exist.")

storage_root = pathlib.Path(os.path.realpath(storage_input))
if str(storage_root) in ("/", "//"):
    sys.exit(f"Storage root '{storage_input}' resolves to '{storage_root}'.")

vm_dir_candidate = storage_root / vm_name
vm_dir_real = None
if os.path.lexists(vm_dir_candidate):
    if not vm_dir_candidate.is_dir():
        sys.exit(f"VM storage path '{vm_dir_candidate}' exists and is not a directory.")
    vm_dir_real = pathlib.Path(os.path.realpath(vm_dir_candidate))

def is_under(path: pathlib.Path, prefix: pathlib.Path) -> bool:
    return path == prefix or prefix in path.parents

if not required_mount and default_mount:
    default_raw = pathlib.Path(default_mount)
    default_real = pathlib.Path(os.path.realpath(default_mount))
    paths_to_check = [storage_input, storage_root]
    if vm_dir_real is not None:
        paths_to_check.append(vm_dir_real)
    if any(is_under(p, default_raw) or is_under(p, default_real) for p in paths_to_check):
        required_mount = default_mount

mount_st = None
if required_mount:
    mount_path = pathlib.Path(os.path.realpath(required_mount))
    if not mount_path.is_dir():
        sys.exit(f"Required storage mount '{mount_path}' does not exist.")
    mount_st = os.stat(mount_path)
    parent_st = os.stat(mount_path.parent)
    if mount_st.st_dev == parent_st.st_dev:
        sys.exit(
            f"Storage path '{storage_root}' is on the same filesystem as '{mount_path.parent}'; '{mount_path}' is not mounted."
        )
    mountinfo = pathlib.Path("/proc/self/mountinfo")
    if mountinfo.is_file():
        mounted_targets = set()
        for line in mountinfo.read_text(encoding="utf-8").splitlines():
            fields = line.split()
            if len(fields) >= 5:
                mounted_targets.add(fields[4].replace("\\040", " "))
        if str(mount_path) not in mounted_targets:
            sys.exit(f"Required storage mount '{mount_path}' is not listed in /proc/self/mountinfo.")
    if os.stat(storage_root).st_dev != mount_st.st_dev:
        sys.exit(
            f"Storage root '{storage_root}' is not on required mount '{mount_path}'."
        )
    if vm_dir_real is not None and os.stat(vm_dir_real).st_dev != mount_st.st_dev:
        sys.exit(
            f"VM storage directory '{vm_dir_real}' is not on required mount '{mount_path}'."
        )

qemu_pw = None
candidates = [requested_qemu_user] if requested_qemu_user else ["libvirt-qemu", "qemu"]
for name in candidates:
    try:
        qemu_pw = pwd.getpwnam(name)
        break
    except KeyError:
        if requested_qemu_user:
            sys.exit(f"Configured VM_QEMU_USER '{requested_qemu_user}' does not exist on this host.")

qemu_gids = set()
if qemu_pw is not None:
    qemu_gids.add(qemu_pw.pw_gid)
    for g in grp.getgrall():
        if qemu_pw.pw_name in g.gr_mem:
            qemu_gids.add(g.gr_gid)

def check_traversal_chain(target_dir: pathlib.Path) -> None:
    cur = pathlib.Path("/")
    ancestors = [cur]
    for part in target_dir.parts[1:]:
        cur = cur / part
        ancestors.append(cur)

    for directory in ancestors:
        st = os.stat(directory)
        mode = stat.S_IMODE(st.st_mode)
        if qemu_pw is not None:
            if qemu_pw.pw_uid == 0:
                can_exec = True
            elif st.st_uid == qemu_pw.pw_uid:
                can_exec = bool(mode & stat.S_IXUSR)
            elif st.st_gid in qemu_gids:
                can_exec = bool(mode & stat.S_IXGRP)
            else:
                can_exec = bool(mode & stat.S_IXOTH)
            if not can_exec:
                sys.exit(
                    f"QEMU user '{qemu_pw.pw_name}' cannot traverse '{directory}' (mode {oct(mode)})."
                )
        else:
            if not bool(mode & stat.S_IXOTH):
                sys.exit(
                    f"Parent directory '{directory}' lacks world execute (+x) traversal permission for QEMU (mode {oct(mode)})."
                )

# Check resolved symlinks for both storage_root and existing VM subdirectory.
check_traversal_chain(storage_root)
if vm_dir_real is not None:
    check_traversal_chain(vm_dir_real)

if not os.access(storage_root, os.W_OK | os.X_OK):
    sys.exit(f"Storage root '{storage_root}' is not writable by current user.")
if vm_dir_real is not None and not os.access(vm_dir_real, os.W_OK | os.X_OK):
    sys.exit(f"VM storage directory '{vm_dir_real}' is not writable by current user.")
PY
}

acquire_provisioning_lock() {
  local lock_file="$VM_STORAGE_ROOT/.${VM_NAME}.provision.lock"
  (umask 007; : >> "$lock_file")
  exec 9>>"$lock_file"
  python3 - "$lock_file" <<'PY'
import fcntl
import sys

lock_path = sys.argv[1]
try:
    fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(f"ERROR: Another provisioning run holds lock {lock_path!r}.")
PY
}

resolve_ssh_public_key() {
  local key_file=""
  if [[ -n "$VM_SSH_PUBLIC_KEY" ]]; then
    :
  elif [[ -n "$VM_SSH_PUBKEY_FILE" ]]; then
    [[ -r "$VM_SSH_PUBKEY_FILE" ]] || die "SSH public key file not readable: $VM_SSH_PUBKEY_FILE"
    key_file="$VM_SSH_PUBKEY_FILE"
  else
    for candidate in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_rsa.pub"; do
      if [[ -r "$candidate" ]]; then
        key_file="$candidate"
        break
      fi
    done
  fi

  if [[ -n "$key_file" ]]; then
    local line_count
    line_count=$(awk 'NF {count++} END {print count+0}' "$key_file")
    (( line_count == 1 )) || die "SSH public key file must contain exactly one non-empty line: $key_file"
    VM_SSH_PUBLIC_KEY=$(awk 'NF {print; exit}' "$key_file")
  fi

  if [[ -z "$VM_SSH_PUBLIC_KEY" ]]; then
    if [[ "$DRY_RUN" == "true" ]]; then
      echo "NOTE: No SSH public key found; using a synthetic placeholder for --dry-run." >&2
      VM_SSH_PUBLIC_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDryRunPlaceholderKeyNotForProduction dry-run@example.invalid"
    else
      die "No SSH public key found. Set VM_SSH_PUBKEY_FILE or VM_SSH_PUBLIC_KEY."
    fi
  fi

  VM_SSH_PUBLIC_KEY=${VM_SSH_PUBLIC_KEY%$'\r'}
  if [[ "$VM_SSH_PUBLIC_KEY" == *$'\n'* ]]; then
    die "VM_SSH_PUBLIC_KEY must be a single line."
  fi
  if [[ ! "$VM_SSH_PUBLIC_KEY" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]]+[^[:cntrl:]\"\\]+)?$ ]]; then
    die "VM_SSH_PUBLIC_KEY is not a valid single-line OpenSSH public key."
  fi
}

render_templates() {
  local dest_dir=$1
  mkdir -p "$dest_dir"

  VM_NAME="$VM_NAME" \
  VM_INSTANCE_ID="$VM_INSTANCE_ID" \
  VM_RAM_MIB="$VM_RAM_MIB" \
  VM_VCPUS="$VM_VCPUS" \
  VM_DISK_PATH="$VM_DISK_PATH" \
  VM_SEED_ISO_PATH="$VM_SEED_ISO_PATH" \
  VM_NETWORK_NAME="$VM_NETWORK_NAME" \
  VM_BRIDGE_NAME="$VM_BRIDGE_NAME" \
  VM_GATEWAY_IP="$VM_GATEWAY_IP" \
  VM_NETMASK="$VM_NETMASK" \
  VM_PREFIX_LEN="$VM_PREFIX_LEN" \
  VM_DHCP_START="$VM_DHCP_START" \
  VM_DHCP_END="$VM_DHCP_END" \
  VM_IP="$VM_IP" \
  VM_MAC="$VM_MAC" \
  VM_SSH_USER="$VM_SSH_USER" \
  VM_SSH_PUBLIC_KEY="$VM_SSH_PUBLIC_KEY" \
  K3S_VERSION="$K3S_VERSION" \
  python3 - "$TEMPLATES_DIR" "$dest_dir" <<'PY'
import os
import pathlib
import re
import sys

templates_dir = pathlib.Path(sys.argv[1])
dest_dir = pathlib.Path(sys.argv[2])

keys = [
    "VM_NAME",
    "VM_INSTANCE_ID",
    "VM_RAM_MIB",
    "VM_VCPUS",
    "VM_DISK_PATH",
    "VM_SEED_ISO_PATH",
    "VM_NETWORK_NAME",
    "VM_BRIDGE_NAME",
    "VM_GATEWAY_IP",
    "VM_NETMASK",
    "VM_PREFIX_LEN",
    "VM_DHCP_START",
    "VM_DHCP_END",
    "VM_IP",
    "VM_MAC",
    "VM_SSH_USER",
    "VM_SSH_PUBLIC_KEY",
    "K3S_VERSION",
]
mapping = {f"__{k}__": os.environ[k] for k in keys}

files = [
    ("libvirt-network.xml.tmpl", "libvirt-network.xml"),
    ("libvirt-domain.xml.tmpl", "libvirt-domain.xml"),
    ("user-data.yaml.tmpl", "user-data"),
    ("meta-data.yaml.tmpl", "meta-data"),
    ("network-config.yaml.tmpl", "network-config"),
]

placeholder_re = re.compile(r"__[A-Z0-9_]+__")

for src_name, dst_name in files:
    text = (templates_dir / src_name).read_text(encoding="utf-8")
    for token, value in mapping.items():
        text = text.replace(token, value)
    leftover = sorted(set(placeholder_re.findall(text)))
    if leftover:
        sys.exit(f"Unreplaced template placeholders in {src_name}: {', '.join(leftover)}")
    (dest_dir / dst_name).write_text(text, encoding="utf-8")
PY
}

sha512_file() {
  local file=$1
  if command -v sha512sum >/dev/null 2>&1; then
    sha512sum "$file" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 512 "$file" | awk '{print tolower($1)}'
  else
    die "Missing required command 'sha512sum' or 'shasum'."
  fi
}

fetch_expected_sha512() {
  if [[ -n "$DEBIAN_IMAGE_SHA512" ]]; then
    printf '%s\n' "$DEBIAN_IMAGE_SHA512" | tr '[:upper:]' '[:lower:]'
    return 0
  fi

  local sums_url="${DEBIAN_IMAGE_BASE_URL%/}/SHA512SUMS"
  local sums_file="$1"
  curl -fsSL --retry 3 --connect-timeout 15 -o "$sums_file" -- "$sums_url"

  local expected
  expected=$(awk -v target="$DEBIAN_IMAGE_FILENAME" '
    {
      name = $2
      sub(/^\*/, "", name)
      if (name == target) {
        print tolower($1)
        exit
      }
    }
  ' "$sums_file")
  [[ "$expected" =~ ^[0-9a-f]{128}$ ]] || die "Could not find SHA-512 checksum for $DEBIAN_IMAGE_FILENAME in $sums_url"
  printf '%s\n' "$expected"
}

ensure_base_image() {
  local image_dir="$VM_STORAGE_ROOT/images"
  local image_path="$image_dir/$DEBIAN_IMAGE_FILENAME"
  local sums_file="$RENDERED_DIR/SHA512SUMS"
  local expected actual tmp_image

  mkdir -p "$image_dir"
  expected=$(fetch_expected_sha512 "$sums_file")

  if [[ -f "$image_path" ]]; then
    actual=$(sha512_file "$image_path")
    if [[ "$actual" == "$expected" ]]; then
      echo "Verified cached Debian base image: $image_path"
      return 0
    fi
    echo "Cached base image checksum mismatch; re-downloading $DEBIAN_IMAGE_FILENAME..." >&2
  fi

  tmp_image=$(mktemp "$image_dir/.${DEBIAN_IMAGE_FILENAME}.XXXXXX")
  TEMP_FILES+=("$tmp_image")
  curl -fsSL --retry 3 --connect-timeout 15 -o "$tmp_image" -- "${DEBIAN_IMAGE_BASE_URL%/}/${DEBIAN_IMAGE_FILENAME}"
  actual=$(sha512_file "$tmp_image")
  [[ "$actual" == "$expected" ]] || die "SHA-512 verification failed for $DEBIAN_IMAGE_FILENAME (expected $expected, got $actual)."
  chmod 0644 "$tmp_image"
  mv "$tmp_image" "$image_path"
  echo "Downloaded and verified Debian base image: $image_path"
}

verify_existing_pool() {
  local active_xml="$RENDERED_DIR/existing-pool-active.xml"
  local inactive_xml="$RENDERED_DIR/existing-pool-inactive.xml"
  virsh -c "$LIBVIRT_URI" pool-dumpxml "$LIBVIRT_POOL_NAME" > "$active_xml"
  virsh -c "$LIBVIRT_URI" pool-dumpxml --inactive "$LIBVIRT_POOL_NAME" > "$inactive_xml"
  python3 - "$active_xml" "$inactive_xml" "$VM_STORAGE_ROOT" "$LIBVIRT_POOL_NAME" <<'PY'
import os
import pathlib
import sys
import xml.etree.ElementTree as ET

active_file, inactive_file, expected_root_raw, pool_name = sys.argv[1:]
expected_root = os.path.realpath(expected_root_raw)

for label, xml_file in (("active", active_file), ("inactive", inactive_file)):
    root = ET.fromstring(pathlib.Path(xml_file).read_text(encoding="utf-8"))
    pool_type = root.attrib.get("type", "")
    target_path = (root.findtext("target/path") or "").strip()
    actual_root = os.path.realpath(target_path) if target_path else ""
    if pool_type != "dir" or actual_root != expected_root:
        sys.exit(
            f"Existing libvirt storage pool '{pool_name}' ({label} XML) does not match expected config "
            f"(expected type=dir path={expected_root}, got type={pool_type} path={actual_root})."
        )
PY
}

ensure_storage_pool() {
  local state
  if virsh -c "$LIBVIRT_URI" pool-info "$LIBVIRT_POOL_NAME" >/dev/null 2>&1; then
    verify_existing_pool
  else
    echo "Defining libvirt storage pool '$LIBVIRT_POOL_NAME' at $VM_STORAGE_ROOT..."
    virsh -c "$LIBVIRT_URI" pool-define-as --name "$LIBVIRT_POOL_NAME" --type dir --target "$VM_STORAGE_ROOT" >/dev/null
  fi
  state=$(virsh -c "$LIBVIRT_URI" pool-info "$LIBVIRT_POOL_NAME" | awk -F: '/^State:/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2}')
  if [[ "$state" != "running" ]]; then
    virsh -c "$LIBVIRT_URI" pool-start "$LIBVIRT_POOL_NAME" >/dev/null
  fi
  virsh -c "$LIBVIRT_URI" pool-autostart "$LIBVIRT_POOL_NAME" >/dev/null
  virsh -c "$LIBVIRT_URI" pool-refresh "$LIBVIRT_POOL_NAME" >/dev/null
}

verify_existing_network() {
  local active_xml="$RENDERED_DIR/existing-network-active.xml"
  local inactive_xml="$RENDERED_DIR/existing-network-inactive.xml"
  virsh -c "$LIBVIRT_URI" net-dumpxml "$VM_NETWORK_NAME" > "$active_xml"
  virsh -c "$LIBVIRT_URI" net-dumpxml --inactive "$VM_NETWORK_NAME" > "$inactive_xml"
  python3 - "$active_xml" "$inactive_xml" "$VM_NETWORK_NAME" "$VM_BRIDGE_NAME" "$VM_GATEWAY_IP" "$VM_NETMASK" "$VM_PREFIX_LEN" "$VM_MAC" "$VM_NAME" "$VM_IP" <<'PY'
import ipaddress
import pathlib
import sys
import xml.etree.ElementTree as ET

active_file, inactive_file, net_name, exp_bridge, exp_gw, exp_mask, exp_prefix_s, exp_mac, exp_host, exp_ip = sys.argv[1:]
exp_prefix = int(exp_prefix_s)
exp_ip_addr = ipaddress.IPv4Address(exp_ip)
exp_mac_l = exp_mac.lower()

for label, xml_file in (("active", active_file), ("inactive", inactive_file)):
    root = ET.fromstring(pathlib.Path(xml_file).read_text(encoding="utf-8"))

    fwd = root.find("forward")
    bridge = root.find("bridge")
    dns = root.find("dns")
    ip_el = next(
        (el for el in root.findall("ip") if el.attrib.get("family", "ipv4") == "ipv4"),
        None,
    )

    if fwd is None or fwd.attrib.get("mode") != "nat":
        sys.exit(f"Existing libvirt network '{net_name}' ({label} XML) is not a NAT network.")
    if bridge is None or bridge.attrib.get("name") != exp_bridge:
        got = bridge.attrib.get("name") if bridge is not None else None
        sys.exit(
            f"Existing libvirt network '{net_name}' ({label} XML) bridge mismatch "
            f"(expected {exp_bridge}, got {got})."
        )
    if dns is not None and dns.attrib.get("enable", "").strip().lower() == "no":
        sys.exit(f"Existing libvirt network '{net_name}' ({label} XML) has DNS disabled (<dns enable='no'/>).")
    if ip_el is None:
        sys.exit(f"Existing libvirt network '{net_name}' ({label} XML) has no IPv4 <ip> configuration.")

    got_gw = ip_el.attrib.get("address", "")
    got_mask = ip_el.attrib.get("netmask", "")
    got_prefix = ip_el.attrib.get("prefix", "")
    mask_ok = False
    if got_mask:
        mask_ok = got_mask == exp_mask
    elif got_prefix:
        try:
            mask_ok = int(got_prefix) == exp_prefix
        except ValueError:
            mask_ok = False
    if got_gw != exp_gw or not mask_ok:
        got_cidr = f"{got_gw}/{got_prefix}" if got_prefix else f"{got_gw} netmask {got_mask}"
        sys.exit(
            f"Existing libvirt network '{net_name}' ({label} XML) subnet mismatch "
            f"(expected {exp_gw}/{exp_prefix} [{exp_mask}], got {got_cidr})."
        )

    for rng in ip_el.findall("dhcp/range"):
        try:
            start_addr = ipaddress.IPv4Address(rng.attrib.get("start", ""))
            end_addr = ipaddress.IPv4Address(rng.attrib.get("end", ""))
        except ValueError as exc:
            sys.exit(f"Existing libvirt network '{net_name}' ({label} XML) has invalid DHCP range: {exc}")
        if start_addr > end_addr:
            sys.exit(
                f"Existing libvirt network '{net_name}' ({label} XML) has inverted DHCP range {start_addr}-{end_addr}."
            )
        if start_addr <= exp_ip_addr <= end_addr:
            sys.exit(
                f"Existing libvirt network '{net_name}' ({label} XML) DHCP range {start_addr}-{end_addr} "
                f"includes guest static IP {exp_ip_addr}."
            )

    hosts = ip_el.findall("dhcp/host")
    matched = any(
        h.attrib.get("mac", "").lower() == exp_mac_l
        and h.attrib.get("ip", "") == exp_ip
        and h.attrib.get("name", "") == exp_host
        for h in hosts
    )
    if not matched:
        sys.exit(
            f"Existing libvirt network '{net_name}' ({label} XML) lacks expected static DHCP host "
            f"(mac={exp_mac_l}, name={exp_host}, ip={exp_ip})."
        )
PY
}

ensure_network() {
  local active
  if virsh -c "$LIBVIRT_URI" net-info "$VM_NETWORK_NAME" >/dev/null 2>&1; then
    verify_existing_network
  else
    echo "Defining libvirt NAT network '$VM_NETWORK_NAME'..."
    virsh -c "$LIBVIRT_URI" net-define "$RENDERED_DIR/libvirt-network.xml" >/dev/null
  fi
  active=$(virsh -c "$LIBVIRT_URI" net-info "$VM_NETWORK_NAME" | awk -F: '/^Active:/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2}')
  if [[ "$active" != "yes" ]]; then
    virsh -c "$LIBVIRT_URI" net-start "$VM_NETWORK_NAME" >/dev/null
  fi
  virsh -c "$LIBVIRT_URI" net-autostart "$VM_NETWORK_NAME" >/dev/null
}

verify_existing_domain() {
  local active_xml="$RENDERED_DIR/existing-domain-active.xml"
  local inactive_xml="$RENDERED_DIR/existing-domain-inactive.xml"
  virsh -c "$LIBVIRT_URI" dumpxml "$VM_NAME" > "$active_xml"
  virsh -c "$LIBVIRT_URI" dumpxml --inactive "$VM_NAME" > "$inactive_xml"
  python3 - "$active_xml" "$inactive_xml" "$VM_NAME" "$VM_DISK_PATH" "$VM_NETWORK_NAME" "$VM_MAC" <<'PY'
import os
import pathlib
import sys
import xml.etree.ElementTree as ET

active_file, inactive_file, vm_name, exp_disk, exp_net, exp_mac = sys.argv[1:]
exp_disk_real = os.path.realpath(exp_disk)
exp_mac_l = exp_mac.lower()

for label, xml_file in (("active", active_file), ("inactive", inactive_file)):
    root = ET.fromstring(pathlib.Path(xml_file).read_text(encoding="utf-8"))
    devices = root.find("devices")
    if devices is None:
        sys.exit(f"Existing libvirt domain '{vm_name}' ({label} XML) has no <devices> section.")

    disks = [d for d in devices.findall("disk") if d.attrib.get("device") == "disk"]
    disk_files = [
        os.path.realpath(d.find("source").attrib["file"])
        for d in disks
        if d.find("source") is not None and "file" in d.find("source").attrib
    ]
    if disk_files != [exp_disk_real]:
        sys.exit(
            f"Existing libvirt domain '{vm_name}' ({label} XML) disk mismatch "
            f"(expected [{exp_disk_real}], got {disk_files})."
        )

    ifaces = devices.findall("interface")
    if len(ifaces) != 1:
        sys.exit(
            f"Existing libvirt domain '{vm_name}' ({label} XML) must have a single NIC (found {len(ifaces)})."
        )
    iface = ifaces[0]
    src = iface.find("source")
    mac = iface.find("mac")
    got_net = src.attrib.get("network", "") if src is not None else ""
    got_mac = mac.attrib.get("address", "").lower() if mac is not None else ""
    if iface.attrib.get("type") != "network" or got_net != exp_net or got_mac != exp_mac_l:
        sys.exit(
            f"Existing libvirt domain '{vm_name}' ({label} XML) NIC mismatch "
            f"(expected network={exp_net} mac={exp_mac_l}, got type={iface.attrib.get('type')} network={got_net} mac={got_mac})."
        )
PY
}

require_cmd python3
validate_inputs
if [[ "$DRY_RUN" == "true" ]]; then
  normalize_storage_root false
else
  normalize_storage_root false
  verify_storage_environment
  normalize_storage_root true
  acquire_provisioning_lock
fi

VM_STORAGE_DIR="$VM_STORAGE_ROOT/$VM_NAME"
VM_DISK_PATH="$VM_STORAGE_DIR/$VM_NAME.qcow2"
VM_SEED_ISO_PATH="$VM_STORAGE_DIR/cidata.iso"

resolve_ssh_public_key

TEMP_FILES=()
PUBLISHED_ARTIFACTS=()
RESTORE_SEED_BACKUP=""
CLEANUP_RENDERED_DIR=false
if [[ -n "$OUTPUT_DIR" ]]; then
  RENDERED_DIR="$OUTPUT_DIR"
else
  RENDERED_DIR=$(mktemp -d)
  if [[ "$DRY_RUN" != "true" ]]; then
    CLEANUP_RENDERED_DIR=true
  fi
fi

cleanup() {
  local f
  if [[ -n "$RESTORE_SEED_BACKUP" && -e "$RESTORE_SEED_BACKUP" ]]; then
    mv "$RESTORE_SEED_BACKUP" "$VM_SEED_ISO_PATH" 2>/dev/null || true
  fi
  if (( ${#PUBLISHED_ARTIFACTS[@]} > 0 )); then
    for f in "${PUBLISHED_ARTIFACTS[@]}"; do
      rm -f "$f" 2>/dev/null || true
    done
  fi
  if (( ${#TEMP_FILES[@]} > 0 )); then
    for f in "${TEMP_FILES[@]}"; do
      rm -rf "$f" 2>/dev/null || true
    done
  fi
  if [[ "$CLEANUP_RENDERED_DIR" == "true" ]]; then
    rm -rf "$RENDERED_DIR"
  fi
}
trap cleanup EXIT

render_templates "$RENDERED_DIR"

if [[ "$DRY_RUN" == "true" ]]; then
  echo "Dry run complete. Rendered files in: $RENDERED_DIR"
  echo "  - $RENDERED_DIR/libvirt-network.xml"
  echo "  - $RENDERED_DIR/libvirt-domain.xml"
  echo "  - $RENDERED_DIR/user-data"
  echo "  - $RENDERED_DIR/meta-data"
  echo "  - $RENDERED_DIR/network-config"
  echo "Planned target:"
  echo "  VM:      $VM_NAME ($VM_VCPUS vCPUs, ${VM_RAM_MIB} MiB RAM, ${VM_DISK_SIZE_GIB} GiB qcow2)"
  echo "  Network: $VM_NETWORK_NAME ($VM_BRIDGE_NAME, $VM_IP/$VM_PREFIX_LEN, gw $VM_GATEWAY_IP)"
  echo "  Disk:    $VM_DISK_PATH"
  echo "  Seed:    $VM_SEED_ISO_PATH"
  echo "  k3s:     $K3S_VERSION"
  exit 0
fi

require_cmd virsh libvirt
require_cmd qemu-img qemu-img
require_cmd xorriso libisoburn
require_cmd curl curl

ensure_storage_pool
ensure_network

if virsh -c "$LIBVIRT_URI" dominfo "$VM_NAME" >/dev/null 2>&1; then
  verify_existing_domain
  echo "VM '$VM_NAME' already exists and matches expected config; preserving existing disk and cloud-init state."
  virsh -c "$LIBVIRT_URI" autostart "$VM_NAME" >/dev/null
  dom_state=$(virsh -c "$LIBVIRT_URI" domstate "$VM_NAME" | awk 'NF {print; exit}')
  if [[ "$dom_state" != "running" ]]; then
    echo "Starting existing VM '$VM_NAME'..."
    virsh -c "$LIBVIRT_URI" start "$VM_NAME" >/dev/null
  fi
  echo "VM domain '$VM_NAME' is running in libvirt ($VM_IP); guest k3s readiness is verified separately."
  echo "Check guest readiness: ssh ${VM_SSH_USER}@${VM_IP} 'cloud-init status --wait && sudo systemctl is-active k3s'"
  exit 0
fi

if [[ -e "$VM_DISK_PATH" ]]; then
  die "Disk already exists for undefined VM '$VM_NAME': $VM_DISK_PATH. Remove or back it up manually before recreating."
fi
if [[ -e "$VM_SEED_ISO_PATH" && ! -f "$VM_SEED_ISO_PATH" ]]; then
  die "Seed ISO path exists and is not a regular file: $VM_SEED_ISO_PATH"
fi

if [[ ! -d "$VM_STORAGE_DIR" ]]; then
  mkdir -p "$VM_STORAGE_DIR"
  chmod 0755 "$VM_STORAGE_DIR"
fi
ensure_base_image

# Stage both QCOW2 disk and seed ISO before publishing final paths so a failed
# ISO build or virsh define never leaves an orphaned disk blocking retries.
tmp_disk=$(mktemp "$VM_STORAGE_DIR/.${VM_NAME}.qcow2.XXXXXX")
TEMP_FILES+=("$tmp_disk")
echo "Creating ${VM_DISK_SIZE_GIB} GiB thin qcow2 disk (staged)..."
qemu-img convert -O qcow2 "$VM_STORAGE_ROOT/images/$DEBIAN_IMAGE_FILENAME" "$tmp_disk"
qemu-img resize "$tmp_disk" "${VM_DISK_SIZE_GIB}G" >/dev/null
chmod 0660 "$tmp_disk"

tmp_iso_dir=$(mktemp -d "$VM_STORAGE_DIR/.cidata.XXXXXX")
TEMP_FILES+=("$tmp_iso_dir")
tmp_iso="$tmp_iso_dir/cidata.iso"
echo "Building NoCloud seed ISO (staged)..."
xorriso -as mkisofs \
  -output "$tmp_iso" \
  -volid cidata \
  -joliet \
  -rock \
  "$RENDERED_DIR/user-data" \
  "$RENDERED_DIR/meta-data" \
  "$RENDERED_DIR/network-config" >/dev/null 2>&1
chmod 0640 "$tmp_iso"

seed_existed=false
seed_backup=""
if [[ -f "$VM_SEED_ISO_PATH" ]]; then
  seed_existed=true
  seed_backup=$(mktemp "$VM_STORAGE_DIR/.cidata.backup.XXXXXX")
  TEMP_FILES+=("$seed_backup")
  cp -p "$VM_SEED_ISO_PATH" "$seed_backup"
fi

mv "$tmp_disk" "$VM_DISK_PATH"
PUBLISHED_ARTIFACTS+=("$VM_DISK_PATH")
mv "$tmp_iso" "$VM_SEED_ISO_PATH"
if [[ "$seed_existed" == "true" ]]; then
  RESTORE_SEED_BACKUP="$seed_backup"
else
  PUBLISHED_ARTIFACTS+=("$VM_SEED_ISO_PATH")
fi
rmdir "$tmp_iso_dir"

echo "Defining and starting VM '$VM_NAME'..."
virsh -c "$LIBVIRT_URI" define "$RENDERED_DIR/libvirt-domain.xml" >/dev/null
# Domain is now defined; keep its disk and seed ISO on any subsequent error.
PUBLISHED_ARTIFACTS=()
RESTORE_SEED_BACKUP=""
virsh -c "$LIBVIRT_URI" autostart "$VM_NAME" >/dev/null
virsh -c "$LIBVIRT_URI" start "$VM_NAME" >/dev/null

echo "VM domain '$VM_NAME' started in libvirt ($VM_IP); guest cloud-init and k3s boot asynchronously."
echo "Inspect boot progress: virsh -c $LIBVIRT_URI console $VM_NAME"
echo "Wait for guest k3s readiness: ssh ${VM_SSH_USER}@${VM_IP} 'cloud-init status --wait && sudo systemctl is-active k3s'"
echo "Fetch kubeconfig once k3s is active: make vm-kubeconfig"
