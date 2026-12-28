# Configs for ARC
# shellcheck disable=SC1073,SC1065,SC1064,SC1072

REPO_ROOT := $(shell cd -- "$$(dirname -- "$(MAKEFILE_LIST)")" && pwd -P)

ifneq (,$(wildcard ./.env))
	include .env
	export
endif

.PHONY: help build push ensure-cluster harden-ssh install-heal uninstall-heal install-cleanup uninstall-cleanup deploy-base deploy-qtile deploy-sftp-viewer deploy-infotb deploy-archnet-cfg deploy-monitoring deploy-vpa deploy-infra get-vpa-recommendations undeploy-base undeploy-qtile undeploy-sftp-viewer undeploy-infotb undeploy-archnet-cfg cleanup-base cleanup-qtile cleanup-qtile-tools test-images test-manifests test-cluster test-audit test-minikube-heal test-minikube-cleanup test-all pre-commit

help:
	@echo "Usage: make [target]"
	@echo ""
	@echo "Targets:"
	@echo "  build                     Build custom runner images"
	@echo "  push                      Push custom runner images to GHCR"
	@echo "  ensure-cluster            Start minikube cluster if not running (uses DEFAULTS=<path>)"
	@echo "  harden-ssh                Disable OpenSSH PerSourcePenalties on minikube nodes"
	@echo "  install-heal              Install and enable the Minikube node-heal timer"
	@echo "  uninstall-heal            Disable and remove the Minikube node-heal timer"
	@echo "  install-cleanup           Install and enable the Minikube node-cleanup timer"
	@echo "  uninstall-cleanup         Disable and remove the Minikube node-cleanup timer"
	@echo "  deploy-base               Deploy base runner scale set"
	@echo "  deploy-qtile              Deploy qtile runner scale set"
	@echo "  deploy-sftp-viewer        Deploy sftp-viewer CI runner scale set (private repo)"
	@echo "  deploy-infotb             Deploy InfoTB CI runner scale set (private repo)"
	@echo "  deploy-archnet-cfg        Deploy archnet-cfg CI runner scale set (private repo)"
	@echo "  deploy-monitoring         Deploy lightweight Prometheus and metrics-server"
	@echo "  deploy-vpa-crds           Install VPA CRDs"
	@echo "  deploy-vpa                Install VPA controllers and RBAC (runner policies applied by deploy scripts)"
	@echo "  deploy-infra              Deploy monitoring, VPA controllers, CRDs, and RBAC"
	@echo "  get-vpa-recommendations   View current VPA resource suggestions"
	@echo "  undeploy-base             Undeploy base runner scale set"
	@echo "  undeploy-qtile            Undeploy qtile runner scale set"
	@echo "  cleanup-base              Force cleanup base-runners namespace"
	@echo "  cleanup-qtile             Force cleanup qtile-runners namespace"
	@echo "  cleanup-qtile-tools       Clear persistent data and remove debug pod"
	@echo "  test-images               Verify binaries and permissions in custom images"
	@echo "  test-manifests            Lint and template Helm manifests"
	@echo "  test-cluster              Verify live cluster state and PVC access"
	@echo "  test-audit                Run deployment and workflow audit regressions"
	@echo "  test-minikube-heal        Run Minikube node-heal regression tests"
	@echo "  test-minikube-cleanup     Run Minikube node-cleanup regression tests"
	@echo "  test-all                  Run manifests, audit, image, and Minikube tests"
	@echo "  pre-commit                Run pre-commit hooks on all files"

build:
	./scripts/images/build_n_push.sh

push:
	./scripts/images/build_n_push.sh --push

DEFAULTS ?= runners/qtile/defaults.sh

ensure-cluster:
	@bash -c 'source $(DEFAULTS) && \
	  profile=$${DEFAULT_MINIKUBE_PROFILE:-prod} && \
	  if ! minikube status -p "$$profile" 2>/dev/null | grep -q Running; then \
	    nodes_arg=""; \
	    [[ "$${MIN_NODES:-1}" -gt 1 ]] && nodes_arg="--nodes=$${MIN_NODES}"; \
	    minikube start -p "$$profile" --keep-context \
	      --driver="$${MINIKUBE_DRIVER:-kvm2}" \
	      --cni="$${MINIKUBE_CNI:-calico}" \
	      $$nodes_arg \
	      $${MINIKUBE_EXTRA_ARGS:-}; \
	  fi && \
	  echo "Labeling runner nodes..." && \
	  ./scripts/minikube/label-runner-nodes.py "$$profile" && \
	  DEFAULT_MINIKUBE_PROFILE="$$profile" ./scripts/minikube/harden-ssh.sh'

# Disable OpenSSH PerSourcePenalties on every minikube node.  Safe to re-run.
# ensure-cluster already calls this internally; the standalone target lets
# users run it ad-hoc if a node was recreated outside of `make ensure-cluster`.
harden-ssh:
	@bash -c 'source $(DEFAULTS) && \
	  DEFAULT_MINIKUBE_PROFILE="$${DEFAULT_MINIKUBE_PROFILE:-prod}" ./scripts/minikube/harden-ssh.sh'

install-heal:
	@set -e; \
	  read -r -p "Install and enable the Minikube node-heal timer for this user? [y/N] " answer; \
	  [[ "$$answer" == [yY] || "$$answer" == [yY][eE][sS] ]] || { echo "Cancelled."; exit 1; }; \
	  service_dir="$$HOME/.config/systemd/user"; \
	  mkdir -p "$$service_dir"; \
	  repo_root="$$(printf '%s' "$(REPO_ROOT)" | sed -e 's/[&|\\\\]/\\\\&/g' -e 's/"/\\\\"/g' -e 's/%/%%/g')"; \
	  sed "s|@REPO_ROOT@|$$repo_root|g" "$(REPO_ROOT)/scripts/minikube/systemd/minikube-heal.service" > "$$service_dir/minikube-heal.service"; \
	  install -m 0644 "$(REPO_ROOT)/scripts/minikube/systemd/minikube-heal.timer" "$$service_dir/minikube-heal.timer"; \
	  systemctl --user daemon-reload; \
	  systemctl --user enable --now minikube-heal.timer

uninstall-heal:
	@read -r -p "Disable and remove the Minikube node-heal timer for this user? [y/N] " answer; \
	  [[ "$$answer" == [yY] || "$$answer" == [yY][eE][sS] ]] || { echo "Cancelled."; exit 1; }; \
	  systemctl --user disable --now minikube-heal.timer 2>/dev/null || true; \
	  rm -f "$$HOME/.config/systemd/user/minikube-heal.service" "$$HOME/.config/systemd/user/minikube-heal.timer"; \
	  systemctl --user daemon-reload

install-cleanup:
	@set -e; \
	  read -r -p "Install and enable the Minikube node-cleanup timer for this user? [y/N] " answer; \
	  [[ "$$answer" == [yY] || "$$answer" == [yY][eE][sS] ]] || { echo "Cancelled."; exit 1; }; \
	  service_dir="$$HOME/.config/systemd/user"; \
	  mkdir -p "$$service_dir"; \
	  repo_root="$$(printf '%s' "$(REPO_ROOT)" | sed -e 's/[&|\\]/\\&/g' -e 's/"/\\"/g' -e 's/%/%%/g')"; \
	  sed "s|@REPO_ROOT@|$$repo_root|g" "$(REPO_ROOT)/scripts/minikube/systemd/minikube-cleanup.service" > "$$service_dir/minikube-cleanup.service"; \
	  install -m 0644 "$(REPO_ROOT)/scripts/minikube/systemd/minikube-cleanup.timer" "$$service_dir/minikube-cleanup.timer"; \
	  systemctl --user daemon-reload; \
	  systemctl --user enable --now minikube-cleanup.timer

uninstall-cleanup:
	@read -r -p "Disable and remove the Minikube node-cleanup timer for this user? [y/N] " answer; \
	  [[ "$$answer" == [yY] || "$$answer" == [yY][eE][sS] ]] || { echo "Cancelled."; exit 1; }; \
	  systemctl --user disable --now minikube-cleanup.timer 2>/dev/null || true; \
	  rm -f "$$HOME/.config/systemd/user/minikube-cleanup.service" "$$HOME/.config/systemd/user/minikube-cleanup.timer"; \
	  systemctl --user daemon-reload

deploy-monitoring:
	@bash -c 'source $(DEFAULTS) && profile=$${DEFAULT_MINIKUBE_PROFILE:-prod} && \
	  kubectl --context "$$profile" apply -f runners/base/manifests/prometheus-lite.yaml && \
	  minikube addons enable metrics-server -p "$$profile"'

VPA_DEPLOY_REF := 3d7edbfc3eff24061d90b8d4b592853b806f9314
VPA_DEPLOY_URL := https://raw.githubusercontent.com/kubernetes/autoscaler/$(VPA_DEPLOY_REF)/vertical-pod-autoscaler/deploy

deploy-vpa-crds:
	@bash -c 'source $(DEFAULTS) && profile=$${DEFAULT_MINIKUBE_PROFILE:-prod} && \
	  kubectl --context "$$profile" apply -f $(VPA_DEPLOY_URL)/vpa-v1-crd-gen.yaml'

deploy-vpa:
	@bash -c 'source $(DEFAULTS) && profile=$${DEFAULT_MINIKUBE_PROFILE:-prod} && \
	  kubectl --context "$$profile" apply -f $(VPA_DEPLOY_URL)/vpa-rbac.yaml && \
	  kubectl --context "$$profile" apply -f $(VPA_DEPLOY_URL)/recommender-deployment.yaml && \
	  kubectl --context "$$profile" apply -f $(VPA_DEPLOY_URL)/updater-deployment.yaml && \
	  kubectl --context "$$profile" apply -f runners/base/manifests/vpa-rbac.yaml'

deploy-infra: ensure-cluster deploy-monitoring deploy-vpa-crds deploy-vpa

get-vpa-recommendations:
	@bash -c 'source $(DEFAULTS) && profile=$${DEFAULT_MINIKUBE_PROFILE:-prod} && kubectl --context "$$profile" get vpa -A'

cleanup-qtile-tools:
	@bash -c 'source $(DEFAULTS) && DEFAULT_MINIKUBE_PROFILE=$${DEFAULT_MINIKUBE_PROFILE:-prod} ./scripts/arc/cleanup-qtile-tools.sh'

test-images:
	chmod +x tests/images/test_images.sh
	./tests/images/test_images.sh

test-manifests:
	chmod +x tests/manifests/lint.sh tests/manifests/lint_test.sh
	./tests/manifests/lint.sh
	./tests/manifests/lint_test.sh

test-audit:
	chmod +x tests/audit/test_findings.sh tests/workflows/test_cleanup_images.sh
	./tests/audit/test_findings.sh
	./tests/workflows/test_cleanup_images.sh
	python3 -m unittest tests/minikube/test_label_runner_nodes.py

test-cluster:
	chmod +x tests/cluster/verify_health.sh
	@bash -c 'source $(DEFAULTS) && DEFAULT_MINIKUBE_PROFILE=$${DEFAULT_MINIKUBE_PROFILE:-prod} ./tests/cluster/verify_health.sh'

test-minikube-heal:
	python3 -m unittest tests/minikube/test_heal_nodes.py

test-minikube-cleanup:
	python3 -m unittest tests/minikube/test_cleanup_nodes.py

test-all: test-manifests test-audit test-images test-minikube-heal test-minikube-cleanup

pre-commit:
	pre-commit run --all-files

deploy-base: deploy-infra
	./scripts/minikube/deploy.sh runners/base/defaults.sh

deploy-qtile: deploy-infra
	@DEFAULT_MINIKUBE_PROFILE=$$(bash -c 'source $(DEFAULTS); echo $${DEFAULT_MINIKUBE_PROFILE:-prod}') ./scripts/arc/ensure-qtile-tools.sh
	./scripts/minikube/deploy.sh runners/qtile/defaults.sh

deploy-sftp-viewer: deploy-infra
	./scripts/minikube/deploy.sh runners/sftp-viewer/defaults.sh

deploy-infotb: deploy-infra
	./scripts/minikube/deploy.sh runners/infotb/defaults.sh

deploy-archnet-cfg: deploy-infra
	./scripts/minikube/deploy.sh runners/archnet-cfg/defaults.sh

undeploy-base:
	./scripts/minikube/undeploy.sh runners/base/defaults.sh

undeploy-qtile:
	./scripts/minikube/undeploy.sh runners/qtile/defaults.sh

undeploy-sftp-viewer:
	./scripts/minikube/undeploy.sh runners/sftp-viewer/defaults.sh

undeploy-infotb:
	./scripts/minikube/undeploy.sh runners/infotb/defaults.sh

undeploy-archnet-cfg:
	./scripts/minikube/undeploy.sh runners/archnet-cfg/defaults.sh

cleanup-base:
	@bash -c 'source $(DEFAULTS) && DEFAULT_MINIKUBE_PROFILE=$${DEFAULT_MINIKUBE_PROFILE:-prod} ./scripts/minikube/cleanup-ns.sh base-runners'

cleanup-qtile:
	@bash -c 'source $(DEFAULTS) && DEFAULT_MINIKUBE_PROFILE=$${DEFAULT_MINIKUBE_PROFILE:-prod} ./scripts/minikube/cleanup-ns.sh qtile-runners'
