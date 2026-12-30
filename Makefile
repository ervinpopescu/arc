# Configs for ARC
# shellcheck disable=SC1073,SC1065,SC1064,SC1072

export REPO_ROOT := $(shell cd -- "$$(dirname -- "$(MAKEFILE_LIST)")" && pwd -P)

ifneq (,$(wildcard ./.env))
	include .env
	export
endif

.PHONY: help build push ensure-cluster harden-ssh install-heal uninstall-heal \
        install-cleanup uninstall-cleanup deploy-base deploy-qtile deploy-sftp-viewer \
        deploy-infotb deploy-archnet-cfg deploy-monitoring deploy-vpa-crds deploy-vpa \
        deploy-infra get-vpa-recommendations undeploy-base undeploy-qtile \
        undeploy-sftp-viewer undeploy-infotb undeploy-archnet-cfg cleanup-base \
        cleanup-qtile cleanup-qtile-tools test-images test-manifests test-cluster \
        test-audit test-minikube-heal test-minikube-cleanup test-all pre-commit \
        check-cluster deploy-job-applier undeploy-job-applier

help:
	@echo "Usage: make [target]"
	@echo ""
	@echo "Targets:"
	@echo "  help                      List available targets"
	@echo "  build                     Build custom runner images"
	@echo "  push                      Push custom runner images to GHCR"
	@echo "  ensure-cluster            Start minikube cluster if not running (uses DEFAULTS=<path>)"
	@echo "  check-cluster             Verify target Kubernetes context reachability (KUBE_CONTEXT / CLUSTER_RUNTIME=k3s)"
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
	@echo "  deploy-job-applier        Deploy job-applier CI runner scale set (private repo)"
	@echo "  deploy-monitoring         Deploy lightweight Prometheus and metrics-server"
	@echo "  deploy-vpa-crds           Install VPA CRDs"
	@echo "  deploy-vpa                Install VPA controllers and RBAC (runner policies applied by deploy scripts)"
	@echo "  deploy-infra              Deploy monitoring, VPA controllers, CRDs, and RBAC"
	@echo "  get-vpa-recommendations   View current VPA resource suggestions"
	@echo "  undeploy-base             Undeploy base runner scale set"
	@echo "  undeploy-qtile            Undeploy qtile runner scale set"
	@echo "  undeploy-sftp-viewer      Undeploy sftp-viewer runner scale set"
	@echo "  undeploy-infotb           Undeploy InfoTB runner scale set"
	@echo "  undeploy-archnet-cfg      Undeploy archnet-cfg runner scale set"
	@echo "  undeploy-job-applier      Undeploy job-applier runner scale set"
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
_RAW_KUBE_CONTEXT := $(strip $(KUBE_CONTEXT))
_RAW_MINIKUBE_PROFILE := $(strip $(DEFAULT_MINIKUBE_PROFILE))
ifneq (,$(and $(_RAW_KUBE_CONTEXT),$(_RAW_MINIKUBE_PROFILE)))
ifneq ($(_RAW_KUBE_CONTEXT),$(_RAW_MINIKUBE_PROFILE))
$(error Conflicting KUBE_CONTEXT '$(_RAW_KUBE_CONTEXT)' and DEFAULT_MINIKUBE_PROFILE '$(_RAW_MINIKUBE_PROFILE)'; set one or match both)
endif
endif
_RESOLVED_CONTEXT := $(or $(_RAW_KUBE_CONTEXT),$(_RAW_MINIKUBE_PROFILE))
ifeq (,$(_RESOLVED_CONTEXT))
_RESOLVED_CONTEXT := $(or $(strip $(if $(wildcard $(DEFAULTS)),$(shell env -u KUBE_CONTEXT -u DEFAULT_MINIKUBE_PROFILE bash -c 'source "$$1" >/dev/null 2>&1; printf "%s" "$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-}}"' _ "$(DEFAULTS)"))),prod)
endif
ifeq (,$(CLUSTER_RUNTIME))
override CLUSTER_RUNTIME := $(if $(filter k3s%,$(_RESOLVED_CONTEXT)),k3s,minikube)
endif
_RT_VALID := $(if $(filter 1,$(words $(CLUSTER_RUNTIME))),$(filter minikube k3s,$(CLUSTER_RUNTIME)))
ifneq (x$(CLUSTER_RUNTIME)x,x$(_RT_VALID)x)
$(error Unsupported CLUSTER_RUNTIME '$(CLUSTER_RUNTIME)'; expected 'minikube' or 'k3s')
endif
override KUBE_CONTEXT := $(_RESOLVED_CONTEXT)
ifeq ($(CLUSTER_RUNTIME),minikube)
override DEFAULT_MINIKUBE_PROFILE := $(_RESOLVED_CONTEXT)
CLUSTER_SCRIPT_DIR := scripts/minikube
else
CLUSTER_SCRIPT_DIR := scripts/cluster
endif
export CLUSTER_RUNTIME KUBE_CONTEXT DEFAULT_MINIKUBE_PROFILE

check-cluster:
	@bash -c 'source $(DEFAULTS) && ctx=$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}} && \
	  kubectl --context "$$ctx" version --request-timeout=5s >/dev/null && \
	  echo "Cluster $$ctx reachable."'

ensure-cluster:
	@bash -c 'source $(DEFAULTS) && \
	  profile=$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}} && \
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
	  DEFAULT_MINIKUBE_PROFILE="$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}}" ./scripts/minikube/harden-ssh.sh'

install-heal install-cleanup uninstall-heal uninstall-cleanup: SHELL := /bin/bash

install-heal install-cleanup:
	@set -e; \
	  kind="$(@:install-%=%)"; \
	  read -r -p "Install and enable the Minikube node-$$kind timer for this user? [y/N] " answer; \
	  [[ "$$answer" == [yY] || "$$answer" == [yY][eE][sS] ]] || { echo "Cancelled."; exit 1; }; \
	  service_dir="$$HOME/.config/systemd/user"; \
	  unit="minikube-$$kind"; \
	  mkdir -p "$$service_dir"; \
	  repo_root="$$(printf '%s' "$$REPO_ROOT" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/%/%%/g' -e 's/[&|\\]/\\&/g')"; \
	  sed "s|@REPO_ROOT@|$$repo_root|g" "$$REPO_ROOT/scripts/minikube/systemd/$$unit.service" > "$$service_dir/$$unit.service"; \
	  install -m 0644 "$$REPO_ROOT/scripts/minikube/systemd/$$unit.timer" "$$service_dir/$$unit.timer"; \
	  systemctl --user daemon-reload; \
	  systemctl --user enable --now "$$unit.timer"

uninstall-heal uninstall-cleanup:
	@kind="$(@:uninstall-%=%)"; \
	  read -r -p "Disable and remove the Minikube node-$$kind timer for this user? [y/N] " answer; \
	  [[ "$$answer" == [yY] || "$$answer" == [yY][eE][sS] ]] || { echo "Cancelled."; exit 1; }; \
	  unit="minikube-$$kind"; \
	  service_dir="$$HOME/.config/systemd/user"; \
	  systemctl --user disable --now "$$unit.timer" 2>/dev/null || true; \
	  rm -f "$$service_dir/$$unit.service" "$$service_dir/$$unit.timer"; \
	  systemctl --user daemon-reload

ifeq ($(CLUSTER_RUNTIME),k3s)
deploy-monitoring:
	@bash -c 'source $(DEFAULTS) && profile=$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}} && \
	  kubectl --context "$$profile" apply -f runners/base/manifests/prometheus-lite.yaml && \
	  kubectl --context "$$profile" -n kube-system rollout status deployment/metrics-server --timeout=60s'
else
deploy-monitoring:
	@bash -c 'source $(DEFAULTS) && profile=$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}} && \
	  kubectl --context "$$profile" apply -f runners/base/manifests/prometheus-lite.yaml && \
	  minikube addons enable metrics-server -p "$$profile"'
endif

VPA_DEPLOY_REF := 3d7edbfc3eff24061d90b8d4b592853b806f9314
VPA_DEPLOY_URL := https://raw.githubusercontent.com/kubernetes/autoscaler/$(VPA_DEPLOY_REF)/vertical-pod-autoscaler/deploy

deploy-vpa-crds:
	@bash -c 'source $(DEFAULTS) && profile=$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}} && \
	  kubectl --context "$$profile" apply -f $(VPA_DEPLOY_URL)/vpa-v1-crd-gen.yaml'

deploy-vpa:
	@bash -c 'source $(DEFAULTS) && profile=$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}} && \
	  kubectl --context "$$profile" apply -f $(VPA_DEPLOY_URL)/vpa-rbac.yaml && \
	  kubectl --context "$$profile" apply -f $(VPA_DEPLOY_URL)/recommender-deployment.yaml && \
	  kubectl --context "$$profile" apply -f $(VPA_DEPLOY_URL)/updater-deployment.yaml && \
	  kubectl --context "$$profile" apply -f runners/base/manifests/vpa-rbac.yaml'

ifeq ($(CLUSTER_RUNTIME),k3s)
deploy-infra: check-cluster deploy-monitoring deploy-vpa-crds deploy-vpa
else
deploy-infra: ensure-cluster deploy-monitoring deploy-vpa-crds deploy-vpa
endif

get-vpa-recommendations:
	@bash -c 'source $(DEFAULTS) && profile=$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}} && kubectl --context "$$profile" get vpa -A'

cleanup-qtile-tools:
	@bash -c 'source $(DEFAULTS) && KUBE_CONTEXT="$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}}" ./scripts/arc/cleanup-qtile-tools.sh'

test-images:
	chmod +x tests/images/test_images.sh
	./tests/images/test_images.sh

test-manifests:
	chmod +x tests/manifests/lint.sh tests/manifests/lint_test.sh
	./tests/manifests/lint.sh
	./tests/manifests/lint_test.sh

test-audit:
	chmod +x tests/audit/test_findings.sh tests/cluster/test_cluster_scripts.sh tests/workflows/test_cleanup_images.sh
	./tests/audit/test_findings.sh
	./tests/cluster/test_cluster_scripts.sh
	bash tests/audit/test_maintenance_units.sh
	./tests/images/test_images_missing.sh
	./tests/workflows/test_cleanup_images.sh
	python3 -m unittest tests/minikube/test_label_runner_nodes.py

test-cluster:
	chmod +x tests/cluster/verify_health.sh
	@bash -c 'source $(DEFAULTS) && KUBE_CONTEXT="$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}}" ./tests/cluster/verify_health.sh'

test-minikube-heal:
	python3 -m unittest tests/minikube/test_heal_nodes.py

test-minikube-cleanup:
	python3 -m unittest tests/minikube/test_cleanup_nodes.py

test-all: test-manifests test-audit test-images test-minikube-heal test-minikube-cleanup

pre-commit:
	pre-commit run --all-files

deploy-base: deploy-infra
	./$(CLUSTER_SCRIPT_DIR)/deploy.sh runners/base/defaults.sh

deploy-qtile: deploy-infra
	@bash -c 'source $(DEFAULTS) && KUBE_CONTEXT="$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}}" ./scripts/arc/ensure-qtile-tools.sh'
	./$(CLUSTER_SCRIPT_DIR)/deploy.sh runners/qtile/defaults.sh

deploy-sftp-viewer: deploy-infra
	./$(CLUSTER_SCRIPT_DIR)/deploy.sh runners/sftp-viewer/defaults.sh

deploy-infotb: deploy-infra
	./$(CLUSTER_SCRIPT_DIR)/deploy.sh runners/infotb/defaults.sh

deploy-archnet-cfg: deploy-infra
	./$(CLUSTER_SCRIPT_DIR)/deploy.sh runners/archnet-cfg/defaults.sh

deploy-job-applier: deploy-infra
	./$(CLUSTER_SCRIPT_DIR)/deploy.sh runners/job-applier/defaults.sh

undeploy-base:
	./$(CLUSTER_SCRIPT_DIR)/undeploy.sh runners/base/defaults.sh

undeploy-qtile:
	./$(CLUSTER_SCRIPT_DIR)/undeploy.sh runners/qtile/defaults.sh

undeploy-sftp-viewer:
	./$(CLUSTER_SCRIPT_DIR)/undeploy.sh runners/sftp-viewer/defaults.sh

undeploy-infotb:
	./$(CLUSTER_SCRIPT_DIR)/undeploy.sh runners/infotb/defaults.sh

undeploy-archnet-cfg:
	./$(CLUSTER_SCRIPT_DIR)/undeploy.sh runners/archnet-cfg/defaults.sh

undeploy-job-applier:
	./$(CLUSTER_SCRIPT_DIR)/undeploy.sh runners/job-applier/defaults.sh

cleanup-base:
	@bash -c 'source $(DEFAULTS) && KUBE_CONTEXT="$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}}" ./$(CLUSTER_SCRIPT_DIR)/cleanup-ns.sh base-runners'

cleanup-qtile:
	@bash -c 'source $(DEFAULTS) && KUBE_CONTEXT="$${KUBE_CONTEXT:-$${DEFAULT_MINIKUBE_PROFILE:-prod}}" ./$(CLUSTER_SCRIPT_DIR)/cleanup-ns.sh qtile-runners'
