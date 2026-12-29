#!/bin/bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/checkout & | %"
export HOME="$tmp/home"
export PATH="$tmp/bin:$PATH"

mkdir -p "$repo/scripts/minikube" "$tmp/bin"
cp "$root/Makefile" "$repo/"
cp -R "$root/scripts/minikube/systemd" "$repo/scripts/minikube/"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\n' "$tmp/systemctl.log" > "$tmp/bin/systemctl"
chmod +x "$tmp/bin/systemctl"

cd "$repo"
repo=$(pwd -P)
for kind in heal cleanup; do
    unit="minikube-$kind"
    unit_dir="$HOME/.config/systemd/user"
    make -s "install-$kind" <<<y
    expected="ExecStart=/usr/bin/env python3 \"${repo//%/%%}/scripts/minikube/$kind-nodes.py\""
    grep -Fx "$expected" "$unit_dir/$unit.service"
    cmp "scripts/minikube/systemd/$unit.timer" "$unit_dir/$unit.timer"
    grep -Fx -- "--user enable --now $unit.timer" "$tmp/systemctl.log"
    make -s "uninstall-$kind" <<<y
    [[ ! -e "$unit_dir/$unit.service" && ! -e "$unit_dir/$unit.timer" ]]
    grep -Fx -- "--user disable --now $unit.timer" "$tmp/systemctl.log"
done

help_output=$(make -s help)
for runner in sftp-viewer infotb archnet-cfg; do
    grep -Eq "^  undeploy-$runner + " <<<"$help_output"
done
touch deploy-vpa-crds
make -n deploy-vpa-crds | grep -F 'vpa-v1-crd-gen.yaml'

echo "Maintenance unit regressions passed."
