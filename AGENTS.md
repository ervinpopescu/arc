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

### CI/CD

`.github/workflows/build-images.yaml`: lint -> build-and-test -> conditional push (main branch only). Triggered by changes to images/, runners/, scripts/, tests/, Makefile, plus weekly schedule. `.github/workflows/cleanup-images.yaml`: monthly cleanup of GHCR versions older than 90 days.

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
