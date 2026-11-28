#!/bin/bash
export DEFAULT_ARC_INSTALLATION_NAME="arc"
export DEFAULT_ARC_NAMESPACE="arc-systems"
export DEFAULT_RUNNERSET_INSTALLATION_NAME="laura-web"
export DEFAULT_RUNNERS_NAMESPACE="laura-web-runners"
export DEFAULT_SECRET_NAME="pre-defined-secret"
export DEFAULT_OVERRIDES_PATH="./runners/laura-web/values.runner-set.yaml"
export DEFAULT_MINIKUBE_PROFILE="${DEFAULT_MINIKUBE_PROFILE:-prod}"
export MINIKUBE_DRIVER="kvm2"
