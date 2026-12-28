# ARC Configuration & Deployment

ARC (Actions Runner Controller) configuration repo: custom GitHub Actions runner images, Helm values, and deployment scripts for Kubernetes (Minikube, profile `prod`, kvm2 driver).

## Architecture

### Image Inheritance

`images/base/Dockerfile` builds `ghcr.io/ervinpopescu/arc-custom-runner:ubuntu-26.04` from Microsoft's dotnet runtime-deps. `images/qtile/Dockerfile` extends the pinned upstream Fedora `qtile-ci-base` image via `ARG QTILE_CI_BASE`. The build script (`scripts/images/build_n_push.sh`) fetches that upstream Dockerfile at a reviewed commit before building the runner. Dependencies are listed in `images/{base,qtile}/deps` files (one package per line).

### Runner Sets (Parameterized Deployment)

Each runner set lives under `runners/{name}/` with:

- `defaults.sh` — shell variables (installation name, namespace, values path, PVC path)
- `values.runner-set.yaml` — Helm values for `gha-runner-scale-set` chart
- `manifests/` — PVCs, VPA policies, debug pods, etc.

`scripts/minikube/deploy.sh` and `undeploy.sh` both take a `defaults.sh` path as their argument and source it for configuration. Deploy uses `helm-diff` for idempotent change detection.

### Tool Cache Persistence

A 50Gi ReadWriteMany PVC (`tool-cache-runnerset`) stores prepared tools for the debug maintenance pod (`scripts/arc/setup-qtile-tools.sh`). Runner pods mount it read-only at `/opt/shared-toolcache`; an init container copies only Rust toolchains/metadata and cargo/bin/uv binaries into a per-pod writable `/opt/hostedtoolcache`. Rust and uv homes, locks, registries, downloads, and build caches remain private to each pod, so job mutations cannot modify shared binaries. The copy costs startup time and per-pod disk for installed toolchains, but never copies the whole cache or creates source hardlinks. The runner user is UID 1001, GID 123 — manifests initialize private files with those ownership/permissions. Clear or update the PVC only after undeploying the qtile scale set; setup, deployment, and cleanup coordinate through the `arc-tool-maintenance-lock` ConfigMap.

### VPA Shadow Deployment

VPA targets a replica=0 shadow deployment (not the StatefulSet directly) with `updateMode: Off` for recommendation-only mode. The shadow deployment is created by `deploy.sh` using envsubst on the VPA manifest.

### Watchdog

A systemd service ensures Minikube auto-restarts on failure or OOM.

### Node Disk Cleanup

`scripts/minikube/cleanup-nodes.sh` runs every 30 minutes via the user timer `minikube-cleanup.timer` (`make install-cleanup`). It operates only on configured runner namespaces and strict random runner work claim names (`^[a-z0-9][a-z0-9-]*-[a-z0-9]{5}-runner-[a-z0-9]{5}-work$`) older than `MIN_AGE_MINUTES` (default 1440, 24h) with no matching pod, PVC, or hostPath reference. It scans all reachable nodes before any delete and aborts non-zero on incomplete API lists (`continue` token), missing nodes vs `kubectl get nodes`, or failed `find` in any namespace. For qualifying Released `k8s.io/minikube-hostpath` (never CSI) Delete PVs with a `status.lastPhaseTransitionTime` >= 24h and no recent folder on disk, it deletes the PV object first via raw DELETE with `uid` + `resourceVersion` preconditions, then removes the folder relative to the entered namespace directory without following symlinks; non-qualifying Released PVs are kept and logged. Orphan folders without a PV are removed in batches of `CLEANUP_BATCH_SIZE` (default 25), capped at `MAX_CLEANUP_BATCHES` (default 20) and `CLEANUP_TIME_BUDGET_SECONDS` (default 1800). It never touches `tool-cache-runnerset`, non-runner namespaces, or other names. It prunes unused images with `crictl rmi --prune` when `/mnt/vda1` usage exceeds 60% (`IMAGE_PRUNE_THRESHOLD_PERCENT`; `FORCE_IMAGE_PRUNE=1` forces it) and warns above 90%. It never restarts kubelet or containerd. `minikube status` is retried `STATUS_ATTEMPTS` times (default 4) `STATUS_RETRY_DELAY_SECONDS` apart (default 15); if it still fails, the run proceeds only when `kubectl get nodes` shows every node Ready. It holds a flock (`DRY_RUN=1` exits 1 if the lock is held).

### CI/CD

`.github/workflows/build-images.yaml`: lint -> build-and-test -> conditional push (main branch only). Triggered by changes to images/, runners/, scripts/, tests/, Makefile, plus weekly schedule. `.github/workflows/cleanup-images.yaml`: monthly cleanup of GHCR versions older than 90 days.

## Repository-first ownership boundary

ARC is the source repository for Kubernetes/Minikube scripts, Helm values and manifests, the Minikube lifecycle script used by the active user `minikube.service`, and the generated user maintenance units installed by `make install-heal` and `make install-cleanup`. It owns the cluster and service requirements, not the host's reverse proxy or general host policy.

- `archnet-cfg` owns all `aslan` system-level `/etc` configuration, including installed host Nginx routing and security. Do not add a host-Nginx writer here.
- `dots` owns user dotfiles and active user units (`minikube.service`, `port-fwd-prometheus.service`).
- The forwarding contract is the dots-owned `kubectl --namespace=monitoring port-forward svc/prometheus 9092:9090`, exposed on loopback `127.0.0.1:9092` for local consumers. This is read-only validation territory; it does not request a public bind or imply host hardening. Do not conflate it with any disabled legacy archnet system unit.

Make source changes in the actual owner repository/worktree, review and commit them there, then use an approved deployment path. Do not edit live host files directly or reload Nginx from this repository. Root privileges in setup documentation are limited to explicitly scoped prerequisites; they are not a general root-managed configuration sandbox.

## Common Commands

### Image Lifecycle

```bash
make build    # Build base + qtile runner images locally
make push     # Build and push images to GHCR (main branch only in CI)
```

### Deployment

```bash
make deploy-base     # Deploy base runner scale set
make deploy-qtile    # Set up qtile tool cache + deploy runner scale set
make undeploy-base   # Uninstall base runner set
make undeploy-qtile  # Uninstall qtile runner set
make deploy-infra    # Deploy Prometheus + VPA
```

### Testing & Validation

```bash
make test-manifests  # Lint Helm charts and verify template substitution
make test-audit      # Exercise deployment and cleanup workflow regressions
make test-minikube-cleanup  # Exercise node disk cleanup against stubbed minikube/kubectl
make test-images     # Verify binaries and permissions in built images
make test-cluster    # Verify live cluster health and PVC access
make test-all        # Run test-manifests + test-audit + test-images
```

### Maintenance & Cleanup

```bash
make cleanup-qtile-tools     # Clear persistent data in PVC and remove debug pod
make cleanup-qtile           # Forcefully remove runner namespace if stuck
make get-vpa-recommendations # View VPA resource suggestions
make pre-commit              # Run pre-commit hooks (shellcheck, hadolint, yaml checks)
```

## Deployment Pre-requisites

- **Environment:** Arch Linux with rootless KVM/libvirt.
- **Minikube Profile:** `prod` (using the `kvm2` driver).
- **GPG Keys:** Ensure `archlinux-keyring` is updated to avoid signature trust issues during local builds.
- **Token:** Set `GITHUB_TOKEN` in a `.env` file (gitignored) for non-interactive deployment.

## Conventions

- All deployment/cleanup scripts must be **idempotent** and handle existing resources gracefully.
- Cleanup scripts must include **confirmation prompts**.
- Pre-commit hooks: shellcheck (shell), hadolint (Dockerfiles), standard yaml/whitespace checks.
- Base runner set targets `github.com/ervinpopescu/arc`; qtile targets `github.com/ervinpopescu/qtile-cmd-client`.
- New features and infrastructure changes should be developed on feature branches and merged to `main` via PR.
- CI: `lint` runs on all branches; `build`/`test` run on all branches; `push` is strictly limited to `main`.
- Use `fsGroup: 123` in manifests to maintain volume write permissions for the `runner` user (UID 1001, GID 123).
