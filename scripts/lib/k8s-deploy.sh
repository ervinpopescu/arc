#!/usr/bin/env bash
# Validate target namespace before any cluster mutation; apply PAT Secret via SSA.
validate_runner_namespace() {
  local runner_ns=$1 overrides_path=${2:-} pvc_yaml=${3:-} values_ns pvc_ns
  if [[ -f "$overrides_path" ]]; then
    values_ns=$(awk '/^namespaceOverride:/ { print $2; exit }' "$overrides_path" | tr -d "\"'")
    [[ -z "$values_ns" || "$runner_ns" == "$values_ns" ]] || {
      echo "ERROR: RUNNER_NAMESPACE '$runner_ns' conflicts with namespaceOverride '$values_ns' in '$overrides_path'." >&2; return 1
    }
  fi
  if [[ -n "$pvc_yaml" ]]; then
    pvc_ns=$(awk '$1 == "namespace:" { print $2; exit }' "$pvc_yaml" | tr -d "\"'")
    [[ -z "$pvc_ns" || "$runner_ns" == "$pvc_ns" ]] || {
      echo "ERROR: RUNNER_NAMESPACE '$runner_ns' conflicts with namespace '$pvc_ns' in '$pvc_yaml'." >&2; return 1
    }
  fi
}

apply_github_secret() {
  local secret_name=$1 ns=$2 token_b64
  token_b64=$(printf '%s' "$GITHUB_TOKEN" | base64 | tr -d '\n')
  if ! command kubectl --context "$KUBE_CONTEXT" apply --server-side \
    --force-conflicts --field-manager=arc-deploy -f - >/dev/null 2>&1 <<EOF
apiVersion: v1
kind: Secret
metadata: { name: "${secret_name}", namespace: "${ns}" }
type: Opaque
data: { github_token: "${token_b64}" }
EOF
  then
    echo "ERROR: failed to create/update secret '${secret_name}' in namespace '${ns}' (kubectl output suppressed to protect credentials)." >&2
    return 1
  fi
  if ! command kubectl --context "$KUBE_CONTEXT" -n "$ns" annotate secret "$secret_name" \
    kubectl.kubernetes.io/last-applied-configuration- >/dev/null 2>&1; then
    echo "ERROR: failed to clear legacy annotation on secret '${secret_name}' in namespace '${ns}' (kubectl output suppressed to protect credentials)." >&2
    return 1
  fi
}
