# Configs for [ARC](https://github.com/actions/actions-runner-controller)

This repository contains configurations, Dockerfiles, and scripts for deploying custom Actions Runner Controller (ARC) runner sets on Kubernetes (Minikube).

## Project Structure

```
.
├── .github/workflows  # CI/CD for building runner images
├── images/            # Dockerfiles for custom runners
│   ├── base/          # Base runner with common deps
│   └── qtile/         # Runner specialized for Qtile development
├── runners/           # Helm values and runner-set configs
├── scripts/           # Deployment and utility scripts
└── Makefile           # Unified interface for management
```

## Prerequisites

### Reproducible CLI tooling (Nix)

A Nix flake provides the repo's CLI, lint, and test tools (`kubectl`, `helm`,
`minikube`, `envsubst`, `jq`, `curl`, `git`, `gnumake`, `python3` with PyYAML,
`shellcheck`, `hadolint`, and `pre-commit`) for `x86_64-linux` and
`aarch64-darwin`:

```bash
nix develop          # Enter devShell with pinned tooling
nix flake check      # Run offline checks (shellcheck, hadolint, YAML, Python, shell tests)
```

`tests/minikube/test_cleanup_nodes.py` runs as `python-cleanup-tests` on Linux
only because it reads `/proc/self/mountinfo` and calls `ionice`; `python-tests`
runs the label and heal suites on both Linux and Darwin.
`tests/manifests/lint.sh` pulls the ARC Helm chart from `ghcr.io`, so run
`make test-manifests` inside `nix develop` when network access is available.

### Packages (Arch Linux)

```bash
# Core
sudo pacman -S libvirt qemu-system-x86 qemu-img dnsmasq

# KVM2 minikube driver (AUR)
yay -S docker-machine-driver-kvm2
```

### One-time system setup

**1. Add your user to the `libvirt` group** (re-login or `newgrp libvirt` to activate):
```bash
sudo usermod -aG libvirt $USER
```

**2. Enable libvirtd:**
```bash
sudo systemctl enable --now libvirtd
```

**3. Set libvirt to use the iptables firewall backend** (avoids conflicts with Docker's iptables rules):
```bash
echo 'firewall_backend = "iptables"' | sudo tee -a /etc/libvirt/network.conf
sudo systemctl restart libvirtd
```

## Quick Start

### 1. Build Images
```bash
make build
make push
```

### 2. Deploy Runners

Deploy the controller and a runner scale set. Prompts for your GitHub PAT if `GITHUB_TOKEN` is not set. The `make deploy-base` and `make deploy-qtile` targets ensure the configured Minikube profile is running; direct `scripts/minikube/deploy.sh` invocation requires an already-running profile.

```bash
# Deploy base runner set
make deploy-base

# Deploy qtile runner set
make deploy-qtile
```

For non-interactive deployment:
```bash
export GITHUB_TOKEN=your_pat_here
make deploy-base
```

Runner undeploy preserves the shared ARC controller used by both runner sets.
To remove that controller separately, set `REMOVE_CONTROLLER=true` and confirm
its removal. Stop the qtile runner set before maintaining or clearing its shared
tool PVC; the maintenance scripts refuse while runners or the scale set exist.

Prepared Rust toolchains and cargo/uv executables are copied from the read-only
PVC into each runner pod at startup. Homes, locks, registries, downloads, and
build caches are private per pod; this preserves job installs/removals but adds
startup copy time and per-pod disk use.

### 3. Cleanup

```bash
make undeploy-base   # Uninstall runner set (preserves shared controller)
make undeploy-qtile   # Uninstall runner set (preserves shared controller)
make cleanup-base    # Force-delete stuck namespace
```

## Multi-node Setup (Minikube)

Minikube deployments default to 2 nodes with Calico CNI (`MIN_NODES=2`, `MINIKUBE_CNI=calico` in `runners/*/defaults.sh`). When `CLUSTER_RUNTIME=minikube` (the default), `make` dispatches to `scripts/minikube/`, which adds worker nodes via `minikube node add`, reconciles `node-role` labels, and configures CoreDNS. Set `MIN_NODES=1` in the relevant `defaults.sh` for single-node Minikube.

## Driver & Cluster Configuration

`Makefile` supports two runtimes selected by `CLUSTER_RUNTIME` (`minikube` by default, or `k3s` automatically when `KUBE_CONTEXT` starts with `k3s`):

- **Minikube (`CLUSTER_RUNTIME=minikube`)**: dispatches to `scripts/minikube/` using `DEFAULT_MINIKUBE_PROFILE` (default `prod`). Setting both `KUBE_CONTEXT` and `DEFAULT_MINIKUBE_PROFILE` to different values fails fast.
- **Single-node k3s (`CLUSTER_RUNTIME=k3s` or `KUBE_CONTEXT=k3s-*`)**: dispatches to cluster-agnostic `scripts/cluster/` using `KUBE_CONTEXT` and `KUBECONFIG`, verifies reachability via `kubectl`, relies on k3s built-in `metrics-server`, and creates `ReadWriteOnce` tool-cache PVCs (existing compatible `ReadWriteMany` PVCs are preserved).

Cluster settings live in `runners/*/defaults.sh`:

| Variable | Default | Description |
|----------|---------|-------------|
| `DEFAULT_MINIKUBE_PROFILE` | `prod` | Minikube profile name |
| `MINIKUBE_DRIVER` | `kvm2` | Minikube driver |
| `MINIKUBE_EXTRA_ARGS` | _(unset)_ | Extra args passed to `minikube start` |
| `MINIKUBE_CNI` | `calico` | CNI plugin (required for multi-node) |
| `MIN_NODES` | `2` | Total node count (control-plane + workers) |

The `kvm2` driver runs each node as a KVM virtual machine via libvirt. It requires `/dev/kvm` access (world-accessible on Arch by default) and the `libvirt` group.

`DEFAULT_MINIKUBE_PROFILE` is resolved once for a Make invocation: an explicit
`.env` or environment value is preserved by the shipped defaults and passed to
cluster startup, infrastructure, runner deployment, and cleanup. Direct scripts
also use the profile in their sourced defaults.

## Rootless Operation

The deployment is fully rootless — no `sudo` is needed for `kubectl`, `minikube`, or `helm`. The only operation that requires elevated privileges is initial one-time system setup (libvirt group, libvirtd service, firewall backend).

## Runner Images

### Base runner (`images/base/`)
Debian-based image extending `mcr.microsoft.com/dotnet/runtime-deps`. Packages are listed in `images/base/deps`.

### Qtile runner (`images/qtile/`)
Fedora-based image extending `qtile-ci-base`. Includes:
- ARC runner binary and container hooks
- `cargo-binstall` (installed to `/usr/local/bin` for use in CI jobs)

Pull requests (including fork PRs) run the read-only lint and image test jobs;
publication is restricted to the protected `main` branch. Configure any required
branch-protection status checks in repository settings.

## Monitoring
```bash
make deploy-monitoring   # Deploy Prometheus lite + metrics-server
make get-vpa-recommendations
kubectl --namespace monitoring port-forward svc/prometheus 9090:9090
```

## Node network self-heal / runbook

If a node loses its IPv4 default route, Calico cannot reach the Kubernetes API service IP. `calico-node` may crash-loop and new pods can remain in `ContainerCreating` with `FailedCreatePodSandBox` events. The node-heal timer checks nodes every two minutes, restarts guest `systemd-networkd` when the default route is missing, and restarts an unready Calico pod after a successful route repair. Workload pods are never deleted; sandbox failures older than 15 minutes are reported as warnings without failing the check.

Install or remove the user timer with `make install-heal` / `make uninstall-heal` (both prompt for confirmation). For manual recovery of the known qtile incident:

```bash
minikube ssh -p prod -n prod-m02 -- sudo systemctl restart systemd-networkd
```

The root trigger for the guest networkd failure has not been determined. The existing `minikube.service` is not modified; do not restart it just to run node healing, since its stop action stops the production cluster.

## Node disk cleanup

The cleanup timer runs every 30 minutes on every Minikube node. It removes runner work dirs under `/mnt/vda1/hostpath-provisioner/<namespace>/` that match `*-runner-*-work`, are older than six hours, and have no PV, PVC, or pod reference. Each run deletes in batches of 25 dirs (`CLEANUP_BATCH_SIZE`), capped at 20 batches and 30 minutes (`MAX_CLEANUP_BATCHES`, `CLEANUP_TIME_BUDGET_SECONDS`); leftovers are picked up by the next run. It prunes unused images only when `/mnt/vda1` is above 60%, and never touches the shared tool cache or kubelet/containerd.

```bash
make install-cleanup    # Install and enable the timer (prompts for confirmation)
DRY_RUN=1 ./scripts/minikube/cleanup-nodes.py   # Report what would be removed or pruned
./scripts/minikube/cleanup-nodes.py --list-leaked-volumes  # Read-only report of dirs with no PV
make uninstall-cleanup  # Disable and remove the timer (prompts for confirmation)
```

The script logs each removal with its size and warns when a Released PV with reclaimPolicy Delete needs manual review; it does not delete PV objects.

## Repository-first ownership and exposure boundary

ARC owns the Kubernetes/Minikube scripts and cluster/service requirements in this repository. The active user `minikube.service` runs ARC's `scripts/minikube/start.sh`; `make install-heal` and `make install-cleanup` generate the ARC-owned user maintenance units. Source changes belong in this repository's feature worktree and require review, commit, and an approved deployment.

Host boundaries remain separate:

- **[archnet-cfg](https://github.com/ervinpopescu/archnet-cfg)** owns all `aslan` system-level `/etc` configuration, including installed host Nginx routing and security. ARC does not write host Nginx configuration or reload Nginx.
- **[dots](https://github.com/ervinpopescu/dots)** owns user dotfiles and active user units (`minikube.service`, `port-fwd-prometheus.service`).
- The forwarding contract is `kubectl --namespace=monitoring port-forward svc/prometheus 9092:9090`, available only on loopback at `127.0.0.1:9092` for local consumers. Read-only checks may inspect the installed unit with `systemctl --user cat port-fwd-prometheus.service`; this contract does not imply a public bind or host hardening. It is distinct from any disabled legacy archnet system unit.

Do not make direct live-host edits, reload services, or treat root access in setup prerequisites as a global root configuration sandbox. Deploy only through the approved owner repository and deployment path.

## Related Repositories

- **[archnet-cfg](https://github.com/ervinpopescu/archnet-cfg)**: `aslan` system-level `/etc` configuration, including installed host Nginx routing and security policy.
- **[dots](https://github.com/ervinpopescu/dots)**: User dotfiles and active user units (`minikube.service`, `port-fwd-prometheus.service`).
