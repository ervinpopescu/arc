#!/usr/bin/env bash

# Load simple KEY=VALUE entries without executing project configuration.
load_project_config() {
  local project_root=${1:?project root is required}
  local config_file="$project_root/.env"
  local line key value

  [[ -f "$config_file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key=${BASH_REMATCH[2]}
    value=${BASH_REMATCH[3]}
    if [[ "$value" == \"*\" && "$value" == *\" ]]; then
      value=${value:1:${#value}-2}
    elif [[ "$value" == \'*\' && "$value" == *\' ]]; then
      value=${value:1:${#value}-2}
    fi
    # Respect explicit caller/Make overrides already present in the environment.
    [[ -n "${!key:-}" ]] && continue
    export "$key=$value"
  done < "$config_file"
}
