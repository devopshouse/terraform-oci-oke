#!/usr/bin/env bash
# Copyright (c) 2026 Oracle Corporation and/or its affiliates.
# Licensed under the Universal Permissive License v 1.0 as shown at https://oss.oracle.com/licenses/upl
#
# local-exec interpreter: kube-exec.sh <cluster_id> <region> <kube_endpoint> <command>
# Runs <command> against a throwaway kubeconfig, never the current context of the machine.
#
# With KUBE_EXEC_TOKEN, KUBE_EXEC_SERVER and KUBE_EXEC_CA (base64), authenticates with the token and does not need the
# OCI CLI. Without a token, creates the kubeconfig with the OCI CLI, using KUBE_EXEC_OCI_PROFILE when set.
set -euo pipefail

if [ "$#" -ne 4 ]; then
  echo "usage: kube-exec.sh <cluster_id> <region> <kube_endpoint> <command>" >&2
  exit 64
fi

cluster_id=$1
region=$2
kube_endpoint=$3
command=$4

api_wait_seconds=${KUBE_EXEC_API_WAIT_SECONDS:-300}
auth_wait_seconds=${KUBE_EXEC_AUTH_WAIT_SECONDS:-15}
api_wait_interval=${KUBE_EXEC_API_WAIT_INTERVAL:-10}

token=${KUBE_EXEC_TOKEN:-}
server=${KUBE_EXEC_SERVER:-}
ca=${KUBE_EXEC_CA:-}
unset KUBE_EXEC_TOKEN

# Without an explicit profile, same resolution order as the OCI CLI: environment, default_profile of oci_cli_rc, DEFAULT.
oci_profile=${KUBE_EXEC_OCI_PROFILE:-${OCI_CLI_PROFILE:-}}
if [ -z "$oci_profile" ]; then
  oci_profile=$(sed -n 's/^default_profile[[:space:]]*=[[:space:]]*//p' "${OCI_CLI_RC_FILE:-$HOME/.oci/oci_cli_rc}" 2>/dev/null | head -n 1 || true)
fi
oci_profile=${oci_profile:-DEFAULT}
oci_auth=${OCI_CLI_AUTH:-api_key}

if [ -n "$token" ]; then
  identity="service account token"
else
  identity="OCI profile ${oci_profile}, auth ${oci_auth}"
fi
access_hint="Check the route to the ${kube_endpoint} of the cluster, control_plane_allowed_cidrs and the credential (${identity})."

die() {
  echo "kube-exec: $*" >&2
  exit 1
}

required_tools="kubectl"
[ -n "$token" ] || required_tools="oci $required_tools"
case "$command" in
  *oci\ *) required_tools="$required_tools oci" ;;
esac
case "$command" in
  *helm\ *) required_tools="$required_tools helm" ;;
esac
for tool in $required_tools; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found in PATH."
done

echo "kube-exec: cluster ${cluster_id}, region ${region}, endpoint ${kube_endpoint}, ${identity}"

work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export KUBECONFIG="$work_dir/kubeconfig"

if [ -n "$token" ]; then
  if [ -z "$server" ] || [ -z "$ca" ]; then
    die "empty API server or CA for the ${kube_endpoint} of $cluster_id."
  fi
  (
    umask 077
    printf '%s\n' \
      'apiVersion: v1' \
      'kind: Config' \
      'current-context: kube-exec' \
      'clusters:' \
      '  - name: kube-exec' \
      '    cluster:' \
      "      server: $server" \
      "      certificate-authority-data: $ca" \
      'users:' \
      '  - name: kube-exec' \
      '    user:' \
      "      token: $token" \
      'contexts:' \
      '  - name: kube-exec' \
      '    context:' \
      '      cluster: kube-exec' \
      '      user: kube-exec' >"$KUBECONFIG"
  )
  token="set"
else
  # --with-auth-context writes the profile to the exec args of the kubeconfig; without it kubectl would use DEFAULT.
  set --
  [ -z "${KUBE_EXEC_OCI_PROFILE:-}" ] || set -- --profile "$KUBE_EXEC_OCI_PROFILE" --with-auth-context
  oci --connection-timeout 10 --read-timeout 60 ce cluster create-kubeconfig \
    --cluster-id "$cluster_id" \
    --region "$region" \
    --file "$KUBECONFIG" \
    --kube-endpoint "$kube_endpoint" \
    --token-version 2.0.0 "$@" >/dev/null || die "failed to create kubeconfig for $cluster_id. $access_hint"
fi

# A bounded number of attempts would not bound the time if one call blocks, so the deadline is measured.
deadline=$((SECONDS + api_wait_seconds))
auth_deadline=$((SECONDS + auth_wait_seconds))
until api_error=$(kubectl --request-timeout=10s get --raw /version 2>&1 >/dev/null); do
  case "$api_error" in
    *Unauthorized*)
      if [ -n "$token" ] && [ "$SECONDS" -ge "$auth_deadline" ]; then
        die "the API rejected the service account token. After a rotation, read the new token with: terraform apply -replace='module.extensions[0].null_resource.service_account_local[\"<key>\"]'"
      fi
      ;;
  esac
  if [ "$SECONDS" -ge "$deadline" ]; then
    die "API not reachable after ${api_wait_seconds}s. $access_hint Last error: $api_error"
  fi
  sleep "$api_wait_interval"
done

can_i=$(kubectl --request-timeout=30s auth can-i '*' '*' 2>/dev/null || true)
if [ "$can_i" != "yes" ]; then
  die "the current identity is not cluster-admin (can-i = '${can_i:-error}'). $access_hint"
fi

rc=0
bash -e -o pipefail -c "$command" || rc=$?
exit "$rc"
