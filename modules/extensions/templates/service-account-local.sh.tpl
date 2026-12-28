set -euo pipefail

secret_name='${secret_name}'
token_file='${token_file}'
token_wait_seconds="$${KUBE_EXEC_TOKEN_WAIT_SECONDS:-60}"
token_wait_interval="$${KUBE_EXEC_TOKEN_WAIT_INTERVAL:-5}"

fail() {
  echo "service-account-local: $*" >&2
  exit 1
}

${rbac_script}
if kubectl get secret -n "$sa_namespace" "$secret_name" >/dev/null 2>&1; then
  secret_type=$(kubectl get secret -n "$sa_namespace" "$secret_name" -o go-template='{{.type}}')
  secret_sa=$(kubectl get secret -n "$sa_namespace" "$secret_name" \
    -o go-template='{{with .metadata.annotations}}{{index . "kubernetes.io/service-account.name"}}{{end}}')
  [ "$secret_type" = "kubernetes.io/service-account-token" ] || fail "Secret $secret_name has type $secret_type."
  [ "$secret_sa" = "$sa_name" ] || fail "Secret $secret_name is annotated for service account '$secret_sa'."
else
  kubectl create -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: $secret_name
  namespace: $sa_namespace
  annotations:
    kubernetes.io/service-account.name: $sa_name
type: kubernetes.io/service-account-token
EOF
fi

# The token controller fills the Secret asynchronously.
deadline=$((SECONDS + token_wait_seconds))
while true; do
  token=$(kubectl get secret -n "$sa_namespace" "$secret_name" \
    -o go-template='{{with .data}}{{with .token}}{{. | base64decode}}{{end}}{{end}}')
  [ -n "$token" ] && break
  [ "$SECONDS" -lt "$deadline" ] || fail "Secret $secret_name has no token after $${token_wait_seconds}s."
  sleep "$token_wait_interval"
done

# The final path only ever holds a complete token.
umask 077
token_dir=$(dirname "$token_file")
mkdir -p "$token_dir"
token_tmp=$(mktemp "$token_dir/.sa-token.XXXXXX")
trap 'rm -f "$token_tmp"' EXIT
printf '%s\n' "$token" >"$token_tmp"
mv "$token_tmp" "$token_file"
