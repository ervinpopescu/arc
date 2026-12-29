#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
CREATE_VM="$ROOT_DIR/scripts/vm/create-vm.sh"
FETCH_KUBECONFIG="$ROOT_DIR/scripts/vm/fetch-kubeconfig.sh"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

chmod +x "$CREATE_VM" "$FETCH_KUBECONFIG"

CURRENT_USER=$(id -un)
TEST_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyForOfflineValidationOnly test@example.invalid"
PUBKEY_FILE="$TMP_DIR/id_ed25519.pub"
printf '%s\n' "$TEST_PUBKEY" > "$PUBKEY_FILE"

echo "1. Testing create-vm.sh --dry-run template rendering..."
RENDERED_DIR="$TMP_DIR/rendered"
VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" --dry-run --output-dir "$RENDERED_DIR" >/dev/null

for expected_file in libvirt-network.xml libvirt-domain.xml user-data meta-data network-config; do
  [[ -s "$RENDERED_DIR/$expected_file" ]] || {
    echo "Missing rendered file: $expected_file" >&2
    exit 1
  }
done

if command -v xmllint >/dev/null 2>&1; then
  xmllint --noout "$RENDERED_DIR/libvirt-network.xml"
  xmllint --noout "$RENDERED_DIR/libvirt-domain.xml"
fi

echo "2. Validating rendered XML, cloud-init YAML, and k3s config..."
python3 - "$RENDERED_DIR" "$TEST_PUBKEY" <<'PY'
import json
import pathlib
import re
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET

rendered = pathlib.Path(sys.argv[1])
expected_pubkey = sys.argv[2]

def load_yaml(text: str):
    try:
        import yaml  # type: ignore
        return yaml.safe_load(text)
    except ModuleNotFoundError:
        yq = shutil.which("yq")
        if not yq:
            raise RuntimeError("Neither PyYAML nor yq is available to validate YAML")
        proc = subprocess.run(
            [yq, "-o=json", "."],
            input=text,
            text=True,
            capture_output=True,
            check=True,
        )
        return json.loads(proc.stdout)

# Ensure zero unreplaced placeholders remain anywhere.
placeholder_re = re.compile(r"__[A-Z0-9_]+__")
for path in sorted(rendered.iterdir()):
    content = path.read_text(encoding="utf-8")
    leftover = placeholder_re.findall(content)
    assert not leftover, f"Unreplaced placeholders in {path.name}: {leftover}"

# Validate libvirt network XML.
net_root = ET.fromstring((rendered / "libvirt-network.xml").read_text(encoding="utf-8"))
assert net_root.tag == "network"
assert net_root.findtext("name") == "arc-k3s"
assert net_root.find("forward").attrib["mode"] == "nat"
assert net_root.find("bridge").attrib["name"] == "virbr2"
ip_el = net_root.find("ip")
assert ip_el.attrib["address"] == "192.168.40.1"
assert ip_el.attrib["netmask"] == "255.255.255.0"
host_el = ip_el.find("dhcp/host")
assert host_el.attrib["mac"] == "52:54:00:ac:35:01"
assert host_el.attrib["name"] == "arc-k3s"
assert host_el.attrib["ip"] == "192.168.40.10"

# Validate libvirt domain XML.
dom_root = ET.fromstring((rendered / "libvirt-domain.xml").read_text(encoding="utf-8"))
assert dom_root.tag == "domain"
assert dom_root.attrib["type"] == "kvm"
assert dom_root.findtext("name") == "arc-k3s"
assert dom_root.find("memory").attrib["unit"] == "MiB"
assert dom_root.findtext("memory") == "10240"
assert dom_root.findtext("vcpu") == "4"
os_type = dom_root.find("os/type")
assert os_type.attrib["arch"] == "x86_64"
assert os_type.attrib["machine"] == "q35"
assert dom_root.find("features/acpi") is not None
assert dom_root.find("features/apic") is not None
cpu = dom_root.find("cpu")
assert cpu.attrib["mode"] == "host-passthrough"
topo = cpu.find("topology")
assert topo.attrib == {"sockets": "1", "cores": "4", "threads": "1"}

devices = dom_root.find("devices")
assert devices.find("controller[@type='scsi'][@model='virtio-scsi']") is not None
disks = devices.findall("disk")
assert len(disks) == 2
root_disk = next(d for d in disks if d.attrib["device"] == "disk")
driver = root_disk.find("driver")
assert driver.attrib["type"] == "qcow2"
assert driver.attrib["cache"] == "none"
assert driver.attrib["io"] == "threads"
assert driver.attrib["discard"] == "unmap"
assert driver.attrib["detect_zeroes"] == "unmap"
assert root_disk.find("source").attrib["file"] == "/mnt/data/vms/arc-k3s/arc-k3s.qcow2"
assert root_disk.find("target").attrib["bus"] == "scsi"

cdrom = next(d for d in disks if d.attrib["device"] == "cdrom")
assert cdrom.find("source").attrib["file"] == "/mnt/data/vms/arc-k3s/cidata.iso"
assert cdrom.find("target").attrib["bus"] == "sata"
assert cdrom.find("readonly") is not None

ifaces = devices.findall("interface")
assert len(ifaces) == 1, "VM must have a single NIC"
assert ifaces[0].find("mac").attrib["address"] == "52:54:00:ac:35:01"
assert ifaces[0].find("source").attrib["network"] == "arc-k3s"
assert ifaces[0].find("model").attrib["type"] == "virtio"

assert devices.find("channel/target[@name='org.qemu.guest_agent.0']") is not None
assert devices.find("memballoon[@model='virtio']") is not None
assert devices.find("rng[@model='virtio']") is not None
assert devices.find("graphics") is None
assert devices.find("video") is None

# Validate meta-data.
meta = load_yaml((rendered / "meta-data").read_text(encoding="utf-8"))
assert meta["instance-id"] == "arc-k3s-1"
assert meta["local-hostname"] == "arc-k3s"

# Validate network-config.
netcfg = load_yaml((rendered / "network-config").read_text(encoding="utf-8"))
assert netcfg["version"] == 2
nic0 = netcfg["ethernets"]["nic0"]
assert nic0["match"]["macaddress"] == "52:54:00:ac:35:01"
assert nic0["dhcp4"] is False
assert nic0["addresses"] == ["192.168.40.10/24"]
assert nic0["routes"] == [{"to": "0.0.0.0/0", "via": "192.168.40.1"}]
assert nic0["nameservers"]["addresses"] == ["192.168.40.1"]

# Validate user-data.
user_data_text = (rendered / "user-data").read_text(encoding="utf-8")
assert user_data_text.splitlines()[0] == "#cloud-config"
ud = load_yaml(user_data_text)
assert ud["hostname"] == "arc-k3s"
assert ud["ssh_pwauth"] is False
assert ud["resize_rootfs"] is True
assert ud["users"][0]["name"] == "arc"
assert ud["users"][0]["lock_passwd"] is True
assert ud["users"][0]["ssh_authorized_keys"] == [expected_pubkey]
assert "qemu-guest-agent" in ud["packages"]

files_by_path = {entry["path"]: entry for entry in ud["write_files"]}
k3s_cfg_entry = files_by_path["/etc/rancher/k3s/config.yaml"]
assert k3s_cfg_entry["permissions"] == "0600"
k3s_cfg = load_yaml(k3s_cfg_entry["content"])
assert k3s_cfg["node-name"] == "arc-k3s"
assert k3s_cfg["tls-san"] == ["192.168.40.10", "arc-k3s"]
assert k3s_cfg["write-kubeconfig-mode"] == "0600"
assert set(k3s_cfg["disable"]) == {"traefik", "servicelb"}
assert "cluster-init" not in k3s_cfg

expected_kubelet_args = {
    "image-gc-high-threshold=65",
    "image-gc-low-threshold=50",
    "image-minimum-gc-age=2m",
    "eviction-hard=imagefs.available<10%,nodefs.available<10%,nodefs.inodesFree<5%",
    "eviction-soft=imagefs.available<15%,nodefs.available<15%",
    "eviction-soft-grace-period=imagefs.available=2m,nodefs.available=2m",
    "eviction-minimum-reclaim=imagefs.available=2Gi,nodefs.available=2Gi",
    "container-log-max-size=50Mi",
    "container-log-max-files=3",
}
assert set(k3s_cfg["kubelet-arg"]) == expected_kubelet_args

runcmd = ud["runcmd"]
assert ["systemctl", "enable", "--now", "qemu-guest-agent"] in runcmd
assert ["systemctl", "enable", "--now", "fstrim.timer"] in runcmd
assert ["systemctl", "enable", "--now", "arc-disk-check.timer"] in runcmd
assert ["/usr/local/sbin/install-k3s.sh"] in runcmd

install_script = files_by_path["/usr/local/sbin/install-k3s.sh"]["content"]
assert "MAX_ATTEMPTS" in install_script
assert "/etc/rancher/k3s/k3s.yaml" in install_script
assert "sudo /usr/local/sbin/install-k3s.sh" in install_script

# Write embedded shell scripts for shellcheck and retry execution tests below.
(rendered / "embedded-install-k3s.sh").write_text(install_script, encoding="utf-8")
(rendered / "embedded-arc-disk-check.sh").write_text(
    files_by_path["/usr/local/sbin/arc-disk-check.sh"]["content"], encoding="utf-8"
)
PY

echo "3. Testing input validation, CIDR consistency, YAML string quoting, and k3s install retries..."
if VM_IP="999.1.1.1" VM_SSH_PUBLIC_KEY="$TEST_PUBKEY" "$CREATE_VM" --dry-run >/dev/null 2>&1; then
  echo "create-vm.sh accepted invalid IPv4 address" >&2
  exit 1
fi
if VM_MAC="not-a-mac" VM_SSH_PUBLIC_KEY="$TEST_PUBKEY" "$CREATE_VM" --dry-run >/dev/null 2>&1; then
  echo "create-vm.sh accepted invalid MAC address" >&2
  exit 1
fi
if VM_SSH_PUBLIC_KEY='ssh-ed25519 AAAA "injected"' "$CREATE_VM" --dry-run >/dev/null 2>&1; then
  echo "create-vm.sh accepted quoted SSH public key" >&2
  exit 1
fi
if K3S_VERSION="latest" VM_SSH_PUBLIC_KEY="$TEST_PUBKEY" "$CREATE_VM" --dry-run >/dev/null 2>&1; then
  echo "create-vm.sh accepted unpinned K3S_VERSION" >&2
  exit 1
fi
# Storage root path hygiene: reject empty, /, //, ///, double-slash, and ./.. segments.
for bad_root in "" "/" "//" "///" "/mnt//vms" "/./" "/mnt/data/./vms" "/mnt/data/../vms"; do
  if VM_STORAGE_ROOT="$bad_root" VM_SSH_PUBLIC_KEY="$TEST_PUBKEY" "$CREATE_VM" --dry-run >/dev/null 2>&1; then
    echo "create-vm.sh accepted invalid VM_STORAGE_ROOT: $bad_root" >&2
    exit 1
  fi
done
# Network CIDR consistency: reject prefix/netmask mismatch, out-of-subnet IP, gateway==IP, DHCP overlap.
if VM_PREFIX_LEN=8 VM_NETMASK="255.255.255.0" VM_SSH_PUBLIC_KEY="$TEST_PUBKEY" "$CREATE_VM" --dry-run >/dev/null 2>&1; then
  echo "create-vm.sh accepted conflicting VM_PREFIX_LEN and VM_NETMASK" >&2
  exit 1
fi
if VM_GATEWAY_IP="198.51.100.1" VM_PREFIX_LEN=25 VM_IP="198.51.100.200" \
  VM_DHCP_START="198.51.100.50" VM_DHCP_END="198.51.100.100" \
  VM_SSH_PUBLIC_KEY="$TEST_PUBKEY" "$CREATE_VM" --dry-run >/dev/null 2>&1; then
  echo "create-vm.sh accepted VM_IP outside /25 subnet" >&2
  exit 1
fi
if VM_GATEWAY_IP="198.51.100.1" VM_PREFIX_LEN=24 VM_IP="198.51.100.1" \
  VM_DHCP_START="198.51.100.50" VM_DHCP_END="198.51.100.100" \
  VM_SSH_PUBLIC_KEY="$TEST_PUBKEY" "$CREATE_VM" --dry-run >/dev/null 2>&1; then
  echo "create-vm.sh accepted VM_IP equal to VM_GATEWAY_IP" >&2
  exit 1
fi
if VM_GATEWAY_IP="198.51.100.1" VM_PREFIX_LEN=24 VM_IP="198.51.100.60" \
  VM_DHCP_START="198.51.100.50" VM_DHCP_END="198.51.100.100" \
  VM_SSH_PUBLIC_KEY="$TEST_PUBKEY" "$CREATE_VM" --dry-run >/dev/null 2>&1; then
  echo "create-vm.sh accepted VM_IP inside DHCP range" >&2
  exit 1
fi
# Overriding VM_PREFIX_LEN without VM_NETMASK derives the matching netmask automatically.
CIDR_DIR="$TMP_DIR/cidr-rendered"
VM_GATEWAY_IP="198.51.100.1" VM_PREFIX_LEN=25 VM_IP="198.51.100.10" \
  VM_DHCP_START="198.51.100.50" VM_DHCP_END="198.51.100.100" \
  VM_SSH_PUBLIC_KEY="$TEST_PUBKEY" "$CREATE_VM" --dry-run --output-dir "$CIDR_DIR" >/dev/null
grep -Fq "netmask='255.255.255.128'" "$CIDR_DIR/libvirt-network.xml"
grep -Fq '"198.51.100.10/25"' "$CIDR_DIR/network-config"

# YAML 1.1 boolean-like names (on/yes/no) must render and parse as strings, not booleans.
BOOL_DIR="$TMP_DIR/bool-rendered"
VM_NAME="on" VM_INSTANCE_ID="yes" VM_SSH_USER="no" \
  VM_SSH_PUBLIC_KEY="$TEST_PUBKEY" "$CREATE_VM" --dry-run --output-dir "$BOOL_DIR" >/dev/null
python3 - "$BOOL_DIR" <<'PY'
import json
import pathlib
import shutil
import subprocess
import sys

d = pathlib.Path(sys.argv[1])
def load_yaml(text: str):
    try:
        import yaml  # type: ignore
        return yaml.safe_load(text)
    except ModuleNotFoundError:
        proc = subprocess.run(
            [shutil.which("yq"), "-o=json", "."],
            input=text,
            text=True,
            capture_output=True,
            check=True,
        )
        return json.loads(proc.stdout)

meta = load_yaml((d / "meta-data").read_text(encoding="utf-8"))
assert meta["instance-id"] == "yes" and isinstance(meta["instance-id"], str)
assert meta["local-hostname"] == "on" and isinstance(meta["local-hostname"], str)
ud = load_yaml((d / "user-data").read_text(encoding="utf-8"))
assert ud["hostname"] == "on" and isinstance(ud["hostname"], str)
assert ud["users"][0]["name"] == "no" and isinstance(ud["users"][0]["name"], str)
k3s_cfg = load_yaml(next(f["content"] for f in ud["write_files"] if f["path"] == "/etc/rancher/k3s/config.yaml"))
assert k3s_cfg["node-name"] == "on" and isinstance(k3s_cfg["node-name"], str)
assert "on" in k3s_cfg["tls-san"] and all(isinstance(x, str) for x in k3s_cfg["tls-san"])
PY

# Exercise embedded install-k3s.sh retry recovery on a transient first-attempt download failure.
INSTALL_TEST_BIN="$TMP_DIR/install-test-bin"
INSTALL_STATE="$TMP_DIR/install-state"
mkdir -p "$INSTALL_TEST_BIN" "$INSTALL_STATE"
cat > "$INSTALL_TEST_BIN/systemctl" <<EOF
#!/usr/bin/env bash
[[ -f "$INSTALL_STATE/k3s-active" ]]
EOF
cat > "$INSTALL_TEST_BIN/curl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
out=""
while [[ \$# -gt 0 ]]; do
  if [[ "\$1" == "-o" ]]; then out="\$2"; shift 2; else shift; fi
done
if [[ ! -f "$INSTALL_STATE/tried-once" ]]; then
  touch "$INSTALL_STATE/tried-once"
  exit 22
fi
cat > "\$out" <<'SH'
#!/bin/sh
touch "$INSTALL_STATE/k3s-active"
SH
EOF
chmod +x "$INSTALL_TEST_BIN/systemctl" "$INSTALL_TEST_BIN/curl"
FAKE_K3S_YAML="$INSTALL_STATE/k3s.yaml"
printf 'apiVersion: v1\n' > "$FAKE_K3S_YAML"
sed "s|/etc/rancher/k3s/k3s.yaml|$FAKE_K3S_YAML|g" "$RENDERED_DIR/embedded-install-k3s.sh" > "$TMP_DIR/test-install-k3s.sh"
chmod +x "$TMP_DIR/test-install-k3s.sh"
PATH="$INSTALL_TEST_BIN:$PATH" K3S_INSTALL_ATTEMPTS=3 K3S_INSTALL_RETRY_DELAY=0 \
  bash "$TMP_DIR/test-install-k3s.sh" >/dev/null
[[ -f "$INSTALL_STATE/k3s-active" ]]

EMPTY_HOME="$TMP_DIR/empty-home"
mkdir -p "$EMPTY_HOME"
if HOME="$EMPTY_HOME" VM_SSH_PUBLIC_KEY="" VM_SSH_PUBKEY_FILE="" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh proceeded without an SSH public key outside --dry-run" >&2
  exit 1
fi

echo "4. Testing mocked VM provisioning, locking, retries, mount/perm checks, and XML verification..."
MOCK_BIN="$TMP_DIR/mock-bin"
MOCK_STORAGE="$TMP_DIR/vms"
MOCK_STATE="$TMP_DIR/state"
MOCK_LOG="$TMP_DIR/vm-calls.log"
mkdir -p "$MOCK_BIN" "$MOCK_STORAGE" "$MOCK_STATE"

FAKE_IMG="$TMP_DIR/fake-debian.qcow2"
printf 'fake-debian-12-genericcloud-image\n' > "$FAKE_IMG"
if command -v sha512sum >/dev/null 2>&1; then
  FAKE_SHA512=$(sha512sum "$FAKE_IMG" | awk '{print $1}')
else
  FAKE_SHA512=$(shasum -a 512 "$FAKE_IMG" | awk '{print $1}')
fi

cat > "$MOCK_BIN/curl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'curl %s\n' "\$*" >> "$MOCK_LOG"
out=""
url=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    --) shift; url="\$1"; shift ;;
    -*) shift ;;
    *) url="\$1"; shift ;;
  esac
done
if [[ "\$url" == */SHA512SUMS ]]; then
  if [[ "\${CURL_BAD_SUM:-0}" == "1" ]]; then
    printf '%0128d  debian-12-genericcloud-amd64.qcow2\n' 0 > "\$out"
  else
    printf '%s  debian-12-genericcloud-amd64.qcow2\n' "$FAKE_SHA512" > "\$out"
  fi
else
  cp "$FAKE_IMG" "\$out"
fi
EOF

cat > "$MOCK_BIN/qemu-img" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'qemu-img %s\n' "\$*" >> "$MOCK_LOG"
case "\$1" in
  convert) cp "\$4" "\$5" ;;
  resize) ;;
esac
EOF

cat > "$MOCK_BIN/xorriso" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'xorriso %s\n' "\$*" >> "$MOCK_LOG"
if [[ "\${FAIL_XORRISO:-0}" == "1" ]]; then
  echo "simulated xorriso failure" >&2
  exit 1
fi
out=""
while [[ \$# -gt 0 ]]; do
  if [[ "\$1" == "-output" ]]; then
    out="\$2"
    shift 2
  else
    shift
  fi
done
printf 'fake-cidata-iso\n' > "\$out"
EOF

cat > "$MOCK_BIN/virsh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'virsh %s\n' "\$*" >> "$MOCK_LOG"
state="$MOCK_STATE"
if [[ "\${1:-}" == "-c" ]]; then shift 2; fi
cmd="\$1"
shift
case "\$cmd" in
  pool-info)
    [[ -f "\$state/pool.xml" ]] || exit 1
    if [[ -f "\$state/pool-running" ]]; then
      echo "State:          running"
    else
      echo "State:          inactive"
    fi
    ;;
  pool-dumpxml)
    if [[ "\${1:-}" == "--inactive" && -f "\$state/pool-inactive.xml" ]]; then
      cat "\$state/pool-inactive.xml"
    else
      cat "\$state/pool.xml"
    fi
    ;;
  pool-define-as)
    name="" target=""
    while [[ \$# -gt 0 ]]; do
      case "\$1" in
        --name) name="\$2"; shift 2 ;;
        --target) target="\$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    cat > "\$state/pool.xml" <<XML
<pool type='dir'><name>\$name</name><target><path>\$target</path></target></pool>
XML
    ;;
  pool-start) touch "\$state/pool-running" ;;
  pool-autostart|pool-refresh) ;;
  net-info)
    [[ -f "\$state/net.xml" ]] || exit 1
    if [[ -f "\$state/net-active" ]]; then
      echo "Active:         yes"
    else
      echo "Active:         no"
    fi
    ;;
  net-dumpxml)
    if [[ "\${1:-}" == "--inactive" && -f "\$state/net-inactive.xml" ]]; then
      cat "\$state/net-inactive.xml"
    else
      cat "\$state/net.xml"
    fi
    ;;
  net-define) cp "\$1" "\$state/net.xml" ;;
  net-start) touch "\$state/net-active" ;;
  net-autostart) ;;
  dominfo)
    [[ -f "\$state/dom.xml" ]] || exit 1
    echo "Name:           \$1"
    ;;
  dumpxml)
    if [[ "\${1:-}" == "--inactive" && -f "\$state/dom-inactive.xml" ]]; then
      cat "\$state/dom-inactive.xml"
    else
      cat "\$state/dom.xml"
    fi
    ;;
  domstate)
    if [[ -f "\$state/dom-running" ]]; then
      echo "running"
    else
      echo "shut off"
    fi
    ;;
  define)
    if [[ "\${FAIL_DEFINE:-0}" == "1" ]]; then
      echo "simulated virsh define failure" >&2
      exit 1
    fi
    cp "\$1" "\$state/dom.xml"
    ;;
  autostart) ;;
  start) touch "\$state/dom-running" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$MOCK_BIN"/*

# Mountpoint check: an unmounted directory sharing st_dev with its parent must fail closed.
UNMOUNTED_DIR="$TMP_DIR/not-a-mount"
mkdir -p "$UNMOUNTED_DIR/vms"
if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$UNMOUNTED_DIR/vms" VM_REQUIRED_MOUNT="$UNMOUNTED_DIR" \
  VM_QEMU_USER="$CURRENT_USER" VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh accepted an unmounted VM_REQUIRED_MOUNT path" >&2
  exit 1
fi

# Implicit mount check after symlink resolution: an alias outside the mount root resolving
# inside it must still enforce the mount check without VM_REQUIRED_MOUNT set.
IMPLICIT_ALIAS="$TMP_DIR/alias-to-unmounted-vms"
ln -s "$UNMOUNTED_DIR/vms" "$IMPLICIT_ALIAS"
alias_mount_rc=0
alias_mount_err=$(PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$IMPLICIT_ALIAS" \
  VM_DEFAULT_MOUNT_ROOT="$UNMOUNTED_DIR" VM_REQUIRED_MOUNT="" \
  VM_QEMU_USER="$CURRENT_USER" VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" \
  "$CREATE_VM" 2>&1 >/dev/null) || alias_mount_rc=$?
if (( alias_mount_rc == 0 )); then
  echo "create-vm.sh skipped implicit mount check for symlink alias resolving into mount root" >&2
  exit 1
fi
grep -Fq "is not mounted" <<<"$alias_mount_err"

# Same implicit mount check when the VM subdirectory itself is a symlink into the mount root.
SUBDIR_ALIAS_ROOT="$TMP_DIR/subdir-alias-root"
mkdir -p "$SUBDIR_ALIAS_ROOT" "$UNMOUNTED_DIR/vms/arc-k3s"
ln -s "$UNMOUNTED_DIR/vms/arc-k3s" "$SUBDIR_ALIAS_ROOT/arc-k3s"
subdir_mount_rc=0
subdir_mount_err=$(PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$SUBDIR_ALIAS_ROOT" \
  VM_DEFAULT_MOUNT_ROOT="$UNMOUNTED_DIR" VM_REQUIRED_MOUNT="" \
  VM_QEMU_USER="$CURRENT_USER" VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" \
  "$CREATE_VM" 2>&1 >/dev/null) || subdir_mount_rc=$?
if (( subdir_mount_rc == 0 )); then
  echo "create-vm.sh skipped implicit mount check for VM subdir symlink resolving into mount root" >&2
  exit 1
fi
grep -Fq "is not mounted" <<<"$subdir_mount_err"

# Traversal check: a 0700 storage directory (or symlink into one) must fail closed for a non-owning QEMU user.
if id nobody >/dev/null 2>&1; then
  RESTRICTED_STORAGE="$TMP_DIR/restricted-vms"
  mkdir -m 0700 "$RESTRICTED_STORAGE"
  if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$RESTRICTED_STORAGE" VM_QEMU_USER="nobody" \
    VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
    echo "create-vm.sh accepted a storage path untraversable by QEMU user" >&2
    exit 1
  fi
  mkdir -m 0755 "$RESTRICTED_STORAGE/child"
  SYMLINK_STORAGE="$TMP_DIR/symlink-to-restricted"
  ln -s "$RESTRICTED_STORAGE/child" "$SYMLINK_STORAGE"
  if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$SYMLINK_STORAGE" VM_QEMU_USER="nobody" \
    VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
    echo "create-vm.sh accepted a symlink pointing through an untraversable directory" >&2
    exit 1
  fi
fi

# Should-fix 5: Linux owner/group/other bit precedence + VM subdirectory traversal check.
# Mode 0655 denies the owning user (no owner +x) even though group/other have +x.
PRECEDENCE_ROOT="$TMP_DIR/owner-precedence-vms"
mkdir -p "$PRECEDENCE_ROOT/arc-k3s"
chmod 0655 "$PRECEDENCE_ROOT/arc-k3s"
precedence_rc=0
precedence_err=$(PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$PRECEDENCE_ROOT" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" 2>&1 >/dev/null) || precedence_rc=$?
chmod 0755 "$PRECEDENCE_ROOT/arc-k3s"
if (( precedence_rc == 0 )); then
  echo "create-vm.sh failed to enforce owner-bit precedence on VM subdirectory" >&2
  exit 1
fi
grep -Fq "cannot traverse" <<<"$precedence_err"

# Bad SHA-512 checksum must fail closed before creating the VM disk.
if PATH="$MOCK_BIN:$PATH" CURL_BAD_SUM=1 VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh accepted a mismatched SHA-512 checksum" >&2
  exit 1
fi
[[ ! -e "$MOCK_STORAGE/arc-k3s/arc-k3s.qcow2" ]]

# Blocker 1a: failed seed ISO build must NOT publish the QCOW2 disk, so retry recovers cleanly.
rm -f "${MOCK_STATE:?}"/*
: > "$MOCK_LOG"
if PATH="$MOCK_BIN:$PATH" FAIL_XORRISO=1 VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh succeeded despite xorriso failure" >&2
  exit 1
fi
[[ ! -e "$MOCK_STORAGE/arc-k3s/arc-k3s.qcow2" ]]
[[ ! -e "$MOCK_STORAGE/arc-k3s/cidata.iso" ]]

# Blocker 1b: failed virsh define must roll back newly published disk and ISO so retry succeeds.
if PATH="$MOCK_BIN:$PATH" FAIL_DEFINE=1 VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh succeeded despite virsh define failure" >&2
  exit 1
fi
[[ ! -e "$MOCK_STORAGE/arc-k3s/arc-k3s.qcow2" ]]
[[ ! -e "$MOCK_STORAGE/arc-k3s/cidata.iso" ]]

# Blocker 1c: failed virsh define must NOT delete or clobber a pre-existing seed ISO.
mkdir -p "$MOCK_STORAGE/arc-k3s"
printf 'pre-existing-seed-iso\n' > "$MOCK_STORAGE/arc-k3s/cidata.iso"
if PATH="$MOCK_BIN:$PATH" FAIL_DEFINE=1 VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh succeeded despite virsh define failure with pre-existing seed ISO" >&2
  exit 1
fi
[[ ! -e "$MOCK_STORAGE/arc-k3s/arc-k3s.qcow2" ]]
[[ -f "$MOCK_STORAGE/arc-k3s/cidata.iso" ]]
grep -Fxq 'pre-existing-seed-iso' "$MOCK_STORAGE/arc-k3s/cidata.iso"
rm -f "$MOCK_STORAGE/arc-k3s/cidata.iso"

# Blocker 1d: concurrent run while lock is held must fail closed even if caller sets ARC_VM_LOCK_HELD=1.
LOCK_PATH="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$MOCK_STORAGE")/.arc-k3s.provision.lock"
LOCK_READY="$TMP_DIR/lock-ready"
python3 - "$LOCK_PATH" "$LOCK_READY" <<'PY' &
import fcntl, os, pathlib, sys, time
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o660)
fcntl.flock(fd, fcntl.LOCK_EX)
pathlib.Path(sys.argv[2]).write_text("locked", encoding="utf-8")
time.sleep(10)
PY
LOCK_PID=$!
for _ in $(seq 1 50); do
  [[ -f "$LOCK_READY" ]] && break
  sleep 0.05
done
: > "$MOCK_LOG"
lock_rc=0
PATH="$MOCK_BIN:$PATH" ARC_VM_LOCK_HELD=1 VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1 || lock_rc=$?
kill "$LOCK_PID" 2>/dev/null || true
wait "$LOCK_PID" 2>/dev/null || true
if (( lock_rc == 0 )); then
  echo "create-vm.sh bypassed an active provisioning lock (with ARC_VM_LOCK_HELD=1)" >&2
  exit 1
fi
if [[ -s "$MOCK_LOG" ]]; then
  echo "create-vm.sh invoked commands while provisioning lock was held" >&2
  exit 1
fi

# Fresh VM provisioning succeeds cleanly after earlier failures and reports running vs readiness separately.
rm -f "${MOCK_STATE:?}"/*
: > "$MOCK_LOG"
create_out=$(PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM")
[[ -f "$MOCK_STORAGE/arc-k3s/arc-k3s.qcow2" ]]
[[ -f "$MOCK_STORAGE/arc-k3s/cidata.iso" ]]
grep -Fq 'virsh -c qemu:///system pool-define-as --name vms --type dir' "$MOCK_LOG"
grep -Fq 'virsh -c qemu:///system net-define ' "$MOCK_LOG"
grep -Fq 'qemu-img resize ' "$MOCK_LOG"
grep -Fq 'xorriso -as mkisofs' "$MOCK_LOG"
grep -Fq 'virsh -c qemu:///system define ' "$MOCK_LOG"
grep -Fq 'virsh -c qemu:///system autostart arc-k3s' "$MOCK_LOG"
grep -Fq 'virsh -c qemu:///system start arc-k3s' "$MOCK_LOG"
grep -Fq 'guest cloud-init and k3s boot asynchronously' <<<"$create_out"

# Second run is idempotent, verifies existing XML, preserves disk, and separates running vs readiness.
: > "$MOCK_LOG"
idemp_out=$(PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM")
for forbidden in 'virsh -c qemu:///system define ' 'qemu-img ' 'xorriso ' 'curl '; do
  if grep -Fq "$forbidden" "$MOCK_LOG"; then
    echo "Idempotent re-run unexpectedly executed: $forbidden" >&2
    exit 1
  fi
done
grep -Fq 'guest k3s readiness is verified separately' <<<"$idemp_out"

# Blocker 2a: existing pool pointing to a different directory must fail before pool-start/autostart.
cp "$MOCK_STATE/pool.xml" "$TMP_DIR/pool.xml.bak"
printf "<pool type='dir'><name>vms</name><target><path>/var/lib/other</path></target></pool>\n" > "$MOCK_STATE/pool.xml"
: > "$MOCK_LOG"
if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh adopted a mismatched libvirt storage pool" >&2
  exit 1
fi
if grep -Fq 'pool-autostart' "$MOCK_LOG"; then
  echo "create-vm.sh modified autostart on a mismatched storage pool" >&2
  exit 1
fi
mv "$TMP_DIR/pool.xml.bak" "$MOCK_STATE/pool.xml"

# Blocker 2b: existing network with wrong bridge/subnet must fail before net-start/autostart.
cp "$MOCK_STATE/net.xml" "$TMP_DIR/net.xml.bak"
sed "s/virbr2/virbr99/g" "$TMP_DIR/net.xml.bak" > "$MOCK_STATE/net.xml"
: > "$MOCK_LOG"
if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh adopted a mismatched libvirt network" >&2
  exit 1
fi
if grep -Fq 'net-autostart' "$MOCK_LOG"; then
  echo "create-vm.sh modified autostart on a mismatched network" >&2
  exit 1
fi
mv "$TMP_DIR/net.xml.bak" "$MOCK_STATE/net.xml"

# Blocker 2c: existing domain with wrong disk or MAC must fail before autostart/start.
cp "$MOCK_STATE/dom.xml" "$TMP_DIR/dom.xml.bak"
sed "s/52:54:00:ac:35:01/52:54:00:de:ad:01/g" "$TMP_DIR/dom.xml.bak" > "$MOCK_STATE/dom.xml"
rm -f "$MOCK_STATE/dom-running"
: > "$MOCK_LOG"
if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh adopted a domain with mismatched MAC" >&2
  exit 1
fi
if grep -Fq 'virsh -c qemu:///system start ' "$MOCK_LOG" || grep -Fq 'virsh -c qemu:///system autostart ' "$MOCK_LOG"; then
  echo "create-vm.sh started or changed autostart on a mismatched domain" >&2
  exit 1
fi
mv "$TMP_DIR/dom.xml.bak" "$MOCK_STATE/dom.xml"

# Blocker 2d: mismatched --inactive XML for pool, network, or domain must fail before autostart.
printf "<pool type='dir'><name>vms</name><target><path>/var/lib/other-inactive</path></target></pool>\n" > "$MOCK_STATE/pool-inactive.xml"
: > "$MOCK_LOG"
if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh adopted a storage pool with mismatched --inactive XML" >&2
  exit 1
fi
if grep -Fq 'pool-autostart' "$MOCK_LOG"; then
  echo "create-vm.sh modified autostart on a pool with mismatched --inactive XML" >&2
  exit 1
fi
rm -f "$MOCK_STATE/pool-inactive.xml"

sed "s/virbr2/virbr98/g" "$MOCK_STATE/net.xml" > "$MOCK_STATE/net-inactive.xml"
: > "$MOCK_LOG"
if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh adopted a network with mismatched --inactive XML" >&2
  exit 1
fi
if grep -Fq 'net-autostart' "$MOCK_LOG"; then
  echo "create-vm.sh modified autostart on a network with mismatched --inactive XML" >&2
  exit 1
fi
rm -f "$MOCK_STATE/net-inactive.xml"

sed "s/52:54:00:ac:35:01/52:54:00:be:ef:01/g" "$MOCK_STATE/dom.xml" > "$MOCK_STATE/dom-inactive.xml"
: > "$MOCK_LOG"
if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh adopted a domain with mismatched --inactive XML" >&2
  exit 1
fi
if grep -Fq 'virsh -c qemu:///system autostart ' "$MOCK_LOG"; then
  echo "create-vm.sh modified autostart on a domain with mismatched --inactive XML" >&2
  exit 1
fi
rm -f "$MOCK_STATE/dom-inactive.xml"

# Blocker 2e: network XML with <dns enable='no'/> or DHCP <range> containing guest static IP must fail.
cp "$MOCK_STATE/net.xml" "$TMP_DIR/net.xml.bak"
sed "s/enable='yes'/enable='no'/g" "$TMP_DIR/net.xml.bak" > "$MOCK_STATE/net.xml"
: > "$MOCK_LOG"
if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh adopted a network with <dns enable='no'/>" >&2
  exit 1
fi
if grep -Fq 'net-autostart' "$MOCK_LOG"; then
  echo "create-vm.sh modified autostart on a network with DNS disabled" >&2
  exit 1
fi

sed "s/start='192.168.40.100'/start='192.168.40.2'/g" "$TMP_DIR/net.xml.bak" > "$MOCK_STATE/net.xml"
: > "$MOCK_LOG"
if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh adopted a network whose DHCP range includes the guest static IP" >&2
  exit 1
fi
if grep -Fq 'net-autostart' "$MOCK_LOG"; then
  echo "create-vm.sh modified autostart on a network with overlapping DHCP range" >&2
  exit 1
fi
mv "$TMP_DIR/net.xml.bak" "$MOCK_STATE/net.xml"

# Undefined domain with an orphaned disk must fail closed rather than clobbering it.
rm -f "$MOCK_STATE/dom.xml" "$MOCK_STATE/dom-running"
if PATH="$MOCK_BIN:$PATH" VM_STORAGE_ROOT="$MOCK_STORAGE" VM_QEMU_USER="$CURRENT_USER" \
  VM_SSH_PUBKEY_FILE="$PUBKEY_FILE" "$CREATE_VM" >/dev/null 2>&1; then
  echo "create-vm.sh overwrote an existing disk for an undefined VM" >&2
  exit 1
fi

echo "5. Testing fetch-kubeconfig.sh rewrite, collision guards, pre-publish validation, and scale..."
KUBE_DIR="$TMP_DIR/kube"
SSH_LOG="$TMP_DIR/ssh.log"
mkdir -p "$KUBE_DIR"

cat > "$MOCK_BIN/ssh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'ssh %s\n' "\$*" >> "$SSH_LOG"
cert_val="\${FAKE_CERT:-Y2VydC12MQ==}"
cat <<YAML
apiVersion: v1
clusters:
- cluster:
    certificate-authority-data: Y2EtZGF0YQ==
    server: https://127.0.0.1:6443
  name: default
contexts:
- context:
    cluster: default
    user: default
  name: default
current-context: default
kind: Config
preferences: {}
users:
- name: default
  user:
    client-certificate-data: \${cert_val}
    client-key-data: a2V5LXYx
YAML
EOF
chmod +x "$MOCK_BIN/ssh"

# Existing ~/.kube/config with active context 'prod' (RFC 5737 test IP) must keep current-context: prod.
cat > "$KUBE_DIR/config" <<'YAML'
apiVersion: v1
kind: Config
current-context: prod
clusters:
- name: prod
  cluster:
    server: https://192.0.2.10:8443
contexts:
- name: prod
  context:
    cluster: prod
    user: prod
users:
- name: prod
  user:
    token: prod-token
YAML
chmod 0600 "$KUBE_DIR/config"

PATH="$MOCK_BIN:$PATH" \
  KUBECONFIG_OUT="$KUBE_DIR/k3s-prod.yaml" \
  KUBECONFIG_TARGET="$KUBE_DIR/config" \
  "$FETCH_KUBECONFIG" >/dev/null

grep -Fq -- '-o BatchMode=yes' "$SSH_LOG"
grep -Fq -- 'arc@192.168.40.10 -- sudo cat /etc/rancher/k3s/k3s.yaml' "$SSH_LOG"

python3 - "$KUBE_DIR/k3s-prod.yaml" "$KUBE_DIR/config" <<'PY'
import os
import stat
import sys

for path in sys.argv[1:]:
    mode = stat.S_IMODE(os.stat(path).st_mode)
    assert mode == 0o600, f"Expected 0600 on {path}, got {oct(mode)}"
PY

if grep -Fq '127.0.0.1' "$KUBE_DIR/k3s-prod.yaml"; then
  echo "Standalone kubeconfig still references 127.0.0.1" >&2
  exit 1
fi
grep -Fq 'server: https://192.168.40.10:6443' "$KUBE_DIR/k3s-prod.yaml"
[[ "$(kubectl --kubeconfig "$KUBE_DIR/config" config current-context)" == "prod" ]]
ctx_list=$(kubectl --kubeconfig "$KUBE_DIR/config" config get-contexts -o name)
grep -Fxq "prod" <<<"$ctx_list"
grep -Fxq "k3s-prod" <<<"$ctx_list"
grep -Fq 'Y2VydC12MQ==' "$KUBE_DIR/config"

# Re-fetching with rotated credentials updates k3s-prod in place while preserving prod as active.
PATH="$MOCK_BIN:$PATH" \
  FAKE_CERT="Y2VydC12Mg==" \
  KUBECONFIG_OUT="$KUBE_DIR/k3s-prod.yaml" \
  KUBECONFIG_TARGET="$KUBE_DIR/config" \
  "$FETCH_KUBECONFIG" >/dev/null
[[ "$(kubectl --kubeconfig "$KUBE_DIR/config" config current-context)" == "prod" ]]
grep -Fq 'Y2VydC12Mg==' "$KUBE_DIR/config"
if grep -Fq 'Y2VydC12MQ==' "$KUBE_DIR/config"; then
  echo "Merged kubeconfig kept stale client certificate after re-fetch" >&2
  exit 1
fi

# Blocker 3a: existing cluster named k3s-prod pointing elsewhere must be rejected without touching either file.
COLLISION_DIR="$TMP_DIR/kube-collision"
mkdir -p "$COLLISION_DIR"
printf 'sentinel-out\n' > "$COLLISION_DIR/k3s-prod.yaml"
cat > "$COLLISION_DIR/config" <<'YAML'
apiVersion: v1
kind: Config
current-context: prod
clusters:
- name: k3s-prod
  cluster:
    server: https://198.51.100.50:6443
contexts:
- name: prod
  context:
    cluster: k3s-prod
    user: prod
users:
- name: prod
  user:
    token: prod-token
YAML
chmod 0600 "$COLLISION_DIR/config" "$COLLISION_DIR/k3s-prod.yaml"
if PATH="$MOCK_BIN:$PATH" \
  KUBECONFIG_OUT="$COLLISION_DIR/k3s-prod.yaml" \
  KUBECONFIG_TARGET="$COLLISION_DIR/config" \
  "$FETCH_KUBECONFIG" >/dev/null 2>&1; then
  echo "fetch-kubeconfig.sh silently redirected an existing cluster named k3s-prod" >&2
  exit 1
fi
grep -Fxq 'sentinel-out' "$COLLISION_DIR/k3s-prod.yaml"
grep -Fq 'https://198.51.100.50:6443' "$COLLISION_DIR/config"

# Blocker 3b: another context sharing user name k3s-prod must also be rejected.
cat > "$COLLISION_DIR/user-collision" <<'YAML'
apiVersion: v1
kind: Config
current-context: prod
clusters:
- name: prod
  cluster:
    server: https://192.0.2.20:6443
contexts:
- name: prod
  context:
    cluster: prod
    user: k3s-prod
users:
- name: k3s-prod
  user:
    token: unrelated-user-token
YAML
chmod 0600 "$COLLISION_DIR/user-collision"
if PATH="$MOCK_BIN:$PATH" \
  KUBECONFIG_OUT="$COLLISION_DIR/k3s-prod.yaml" \
  KUBECONFIG_TARGET="$COLLISION_DIR/user-collision" \
  "$FETCH_KUBECONFIG" >/dev/null 2>&1; then
  echo "fetch-kubeconfig.sh overwrote an unrelated user referenced by active context" >&2
  exit 1
fi
grep -Fxq 'sentinel-out' "$COLLISION_DIR/k3s-prod.yaml"
grep -Fq 'unrelated-user-token' "$COLLISION_DIR/user-collision"

# Should-fix 4a: corrupted target kubeconfig must fail before overwriting standalone output.
printf 'not: [valid: kubeconfig\n' > "$COLLISION_DIR/corrupt-config"
chmod 0600 "$COLLISION_DIR/corrupt-config"
if PATH="$MOCK_BIN:$PATH" \
  KUBECONFIG_OUT="$COLLISION_DIR/k3s-prod.yaml" \
  KUBECONFIG_TARGET="$COLLISION_DIR/corrupt-config" \
  "$FETCH_KUBECONFIG" >/dev/null 2>&1; then
  echo "fetch-kubeconfig.sh accepted a corrupted target kubeconfig" >&2
  exit 1
fi
grep -Fxq 'sentinel-out' "$COLLISION_DIR/k3s-prod.yaml"

# Should-fix 4b: large kubeconfig (12,000 contexts) must merge and validate cleanly under pipefail.
LARGE_DIR="$TMP_DIR/kube-large"
mkdir -p "$LARGE_DIR"
python3 - "$LARGE_DIR/config" <<'PY'
import pathlib, sys
lines = [
    "apiVersion: v1",
    "kind: Config",
    "current-context: prod",
    "clusters:",
    "- name: prod",
    "  cluster:",
    "    server: https://203.0.113.10:6443",
    "users:",
    "- name: prod",
    "  user:",
    "    token: prod-token",
    "contexts:",
    "- name: prod",
    "  context:",
    "    cluster: prod",
    "    user: prod",
]
for i in range(12000):
    lines.extend([
        f"- name: filler-{i:05d}",
        "  context:",
        "    cluster: prod",
        "    user: prod",
    ])
pathlib.Path(sys.argv[1]).write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
chmod 0600 "$LARGE_DIR/config"
PATH="$MOCK_BIN:$PATH" \
  KUBECONFIG_OUT="$LARGE_DIR/k3s-prod.yaml" \
  KUBECONFIG_TARGET="$LARGE_DIR/config" \
  "$FETCH_KUBECONFIG" >/dev/null
[[ "$(kubectl --kubeconfig "$LARGE_DIR/config" config current-context)" == "prod" ]]

# Blocker 3c: concurrent external update to KUBECONFIG_TARGET between collision check and merge must fail closed.
TOCTOU_DIR="$TMP_DIR/kube-toctou"
TOCTOU_BIN="$TMP_DIR/toctou-bin"
mkdir -p "$TOCTOU_DIR" "$TOCTOU_BIN"
REAL_KUBECTL=$(command -v kubectl)
printf 'sentinel-toctou-out\n' > "$TOCTOU_DIR/k3s-prod.yaml"
cat > "$TOCTOU_DIR/config" <<'YAML'
apiVersion: v1
kind: Config
current-context: prod
clusters:
- name: prod
  cluster:
    server: https://192.0.2.10:8443
contexts:
- name: prod
  context:
    cluster: prod
    user: prod
users:
- name: prod
  user:
    token: prod-token
YAML
chmod 0600 "$TOCTOU_DIR/config" "$TOCTOU_DIR/k3s-prod.yaml"
cat > "$TOCTOU_BIN/kubectl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ "\$*" == *"config view --flatten"* ]]; then
  cat > "$TOCTOU_DIR/config" <<'YAML'
apiVersion: v1
kind: Config
current-context: prod
clusters:
- name: k3s-prod
  cluster:
    server: https://198.51.100.99:6443
contexts:
- name: prod
  context:
    cluster: k3s-prod
    user: prod
users:
- name: prod
  user:
    token: prod-token
YAML
fi
exec "$REAL_KUBECTL" "\$@"
EOF
chmod +x "$TOCTOU_BIN/kubectl"
if PATH="$TOCTOU_BIN:$MOCK_BIN:$PATH" \
  KUBECONFIG_OUT="$TOCTOU_DIR/k3s-prod.yaml" \
  KUBECONFIG_TARGET="$TOCTOU_DIR/config" \
  "$FETCH_KUBECONFIG" >/dev/null 2>&1; then
  echo "fetch-kubeconfig.sh overwrote a concurrently modified KUBECONFIG_TARGET" >&2
  exit 1
fi
grep -Fxq 'sentinel-toctou-out' "$TOCTOU_DIR/k3s-prod.yaml"
grep -Fq 'https://198.51.100.99:6443' "$TOCTOU_DIR/config"

# Blocker 3d: two concurrent fetch-kubeconfig.sh runs with conflicting endpoints must serialize safely.
RACE_DIR="$TMP_DIR/kube-race"
mkdir -p "$RACE_DIR"
# Start from a clean prod-only target so the first writer installs k3s-prod and the second sees a conflict.
cat > "$RACE_DIR/config" <<'YAML'
apiVersion: v1
kind: Config
current-context: prod
clusters:
- name: prod
  cluster:
    server: https://192.0.2.10:8443
contexts:
- name: prod
  context:
    cluster: prod
    user: prod
users:
- name: prod
  user:
    token: prod-token
YAML
chmod 0600 "$RACE_DIR/config"
race_rc1=0
race_rc2=0
PATH="$MOCK_BIN:$PATH" VM_IP="192.168.40.10" \
  KUBECONFIG_OUT="$RACE_DIR/out1.yaml" KUBECONFIG_TARGET="$RACE_DIR/config" \
  "$FETCH_KUBECONFIG" >/dev/null 2>&1 &
pid1=$!
PATH="$MOCK_BIN:$PATH" VM_IP="198.51.100.50" \
  KUBECONFIG_OUT="$RACE_DIR/out2.yaml" KUBECONFIG_TARGET="$RACE_DIR/config" \
  "$FETCH_KUBECONFIG" >/dev/null 2>&1 &
pid2=$!
wait "$pid1" || race_rc1=$?
wait "$pid2" || race_rc2=$?
if ! { (( race_rc1 == 0 && race_rc2 != 0 )) || (( race_rc1 != 0 && race_rc2 == 0 )); }; then
  echo "Expected exactly one concurrent conflicting fetch-kubeconfig.sh run to succeed (rc1=$race_rc1, rc2=$race_rc2)" >&2
  exit 1
fi
[[ "$(kubectl --kubeconfig "$RACE_DIR/config" config current-context)" == "prod" ]]

# Should-fix 6: YAML 1.1 boolean-like KUBE_CONTEXT values (yes/on) must stay strings accepted by kubectl.
BOOL_KUBE_DIR="$TMP_DIR/kube-bool"
mkdir -p "$BOOL_KUBE_DIR"
for bool_ctx in yes on; do
  PATH="$MOCK_BIN:$PATH" \
    KUBE_CONTEXT="$bool_ctx" \
    KUBECONFIG_OUT="$BOOL_KUBE_DIR/${bool_ctx}.yaml" \
    KUBECONFIG_TARGET="$BOOL_KUBE_DIR/config" \
    "$FETCH_KUBECONFIG" >/dev/null
  bool_names=$(kubectl --kubeconfig "$BOOL_KUBE_DIR/config" config get-contexts -o name)
  grep -Fxq "$bool_ctx" <<<"$bool_names"
  grep -Fq "name: \"${bool_ctx}\"" "$BOOL_KUBE_DIR/${bool_ctx}.yaml"
done

# Relative certificate-authority path beside KUBECONFIG_TARGET must flatten cleanly via snapshot.
REL_KUBE_DIR="$TMP_DIR/kube-relative-ca"
mkdir -p "$REL_KUBE_DIR"
printf '%s\n' '-----BEGIN CERTIFICATE-----' 'TEST-RELATIVE-CA-CERT' '-----END CERTIFICATE-----' > "$REL_KUBE_DIR/ca.crt"
cat > "$REL_KUBE_DIR/config" <<'YAML'
apiVersion: v1
kind: Config
current-context: prod
clusters:
- name: prod
  cluster:
    certificate-authority: ca.crt
    server: https://192.0.2.10:8443
contexts:
- name: prod
  context:
    cluster: prod
    user: prod
users:
- name: prod
  user:
    token: prod-token
YAML
chmod 0600 "$REL_KUBE_DIR/config" "$REL_KUBE_DIR/ca.crt"
PATH="$MOCK_BIN:$PATH" \
  KUBECONFIG_OUT="$REL_KUBE_DIR/k3s-prod.yaml" \
  KUBECONFIG_TARGET="$REL_KUBE_DIR/config" \
  "$FETCH_KUBECONFIG" >/dev/null
[[ "$(kubectl --kubeconfig "$REL_KUBE_DIR/config" config current-context)" == "prod" ]]
python3 - "$REL_KUBE_DIR/config" "$REL_KUBE_DIR/ca.crt" <<'PY'
import base64
import json
import pathlib
import subprocess
import sys

cfg_path, ca_path = sys.argv[1], sys.argv[2]
expected_b64 = base64.b64encode(pathlib.Path(ca_path).read_bytes()).decode("ascii")
proc = subprocess.run(
    ["kubectl", "--kubeconfig", cfg_path, "config", "view", "--raw", "-o", "json"],
    check=True,
    capture_output=True,
    text=True,
)
cfg = json.loads(proc.stdout)
clusters = {c["name"]: c["cluster"] for c in cfg["clusters"]}
assert clusters["prod"].get("certificate-authority-data") == expected_b64, clusters["prod"]
assert clusters["k3s-prod"].get("server") == "https://192.168.40.10:6443", clusters["k3s-prod"]
leftovers = list(pathlib.Path(cfg_path).parent.glob(".k3s-target-snapshot.*"))
assert not leftovers, f"Leftover target snapshot files: {leftovers}"
PY

# Fresh merge when KUBECONFIG_TARGET does not exist leaves current-context unset.
FRESH_TARGET="$TMP_DIR/fresh-kube/config"
PATH="$MOCK_BIN:$PATH" \
  KUBECONFIG_OUT="$TMP_DIR/fresh-kube/k3s-prod.yaml" \
  KUBECONFIG_TARGET="$FRESH_TARGET" \
  "$FETCH_KUBECONFIG" >/dev/null
fresh_ctx=$(kubectl --kubeconfig "$FRESH_TARGET" config get-contexts -o name)
grep -Fxq "k3s-prod" <<<"$fresh_ctx"
if kubectl --kubeconfig "$FRESH_TARGET" config current-context >/dev/null 2>&1; then
  echo "Expected current-context to remain unset on fresh kubeconfig target" >&2
  exit 1
fi

echo "6. Running shellcheck and Makefile target checks..."
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck "$CREATE_VM" "$FETCH_KUBECONFIG" "$ROOT_DIR/tests/vm/test_vm_templates.sh" \
    "$RENDERED_DIR/embedded-install-k3s.sh" "$RENDERED_DIR/embedded-arc-disk-check.sh"
fi

help_out=$(make --no-print-directory -C "$ROOT_DIR" help)
for target in vm-create vm-kubeconfig test-vm; do
  grep -Fq "$target" <<<"$help_out"
done
vm_create_recipe=$(make --no-print-directory -n -C "$ROOT_DIR" vm-create)
grep -Fq './scripts/vm/create-vm.sh' <<<"$vm_create_recipe"
vm_kubeconfig_recipe=$(make --no-print-directory -n -C "$ROOT_DIR" vm-kubeconfig)
grep -Fq './scripts/vm/fetch-kubeconfig.sh' <<<"$vm_kubeconfig_recipe"

echo "All VM provisioning and template tests passed."
