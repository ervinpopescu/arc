#!/usr/bin/env bash

export DEFAULT_ARC_INSTALLATION_NAME="${DEFAULT_ARC_INSTALLATION_NAME:-arc}"
export DEFAULT_ARC_NAMESPACE="${DEFAULT_ARC_NAMESPACE:-arc-systems}"
export DEFAULT_RUNNERSET_INSTALLATION_NAME="${DEFAULT_RUNNERSET_INSTALLATION_NAME:-arc-runner-set}"
export DEFAULT_RUNNERS_NAMESPACE="${DEFAULT_RUNNERS_NAMESPACE:-arc-runners}"
export DEFAULT_SECRET_NAME="${DEFAULT_SECRET_NAME:-pre-defined-secret}"

prompt() {
  local msg=$1 default=$2 var_name=$3 use_default=${4:-false} var
  if [[ -n "${!var_name}" ]]; then
    echo "${!var_name}"
  elif [[ "$use_default" == true ]]; then
    echo "$default"
  else
    read -rp "$msg [$default]: " var
    echo "${var:-$default}"
  fi
}
