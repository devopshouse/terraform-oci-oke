# Runs with sh on the operator and with bash in local mode.
set -e

label_key='${label_key}'
state_id='${state_id}'

# kind/namespace/name of every object of service_accounts, one per line.
desired='${desired}'

# An object without the label is adopted; one with the label of another state is left to it.
printf '%s\n' "$desired" | while IFS=/ read -r kind namespace name; do
  [ -n "$kind" ] || continue
  set -- -- "$kind" "$name"
  [ -z "$namespace" ] || set -- -n "$namespace" "$@"
  owner=$(kubectl get -o go-template="{{with .metadata.labels}}{{with index . \"$label_key\"}}{{.}}{{end}}{{end}}" "$@" </dev/null)
  if [ -z "$owner" ]; then
    kubectl label "$@" "$label_key=$state_id" </dev/null
  elif [ "$owner" != "$state_id" ]; then
    echo "service-account: $kind $name is managed by state $owner; it is not deleted when removed from service_accounts." >&2
  fi
done

# Bindings first. Deleting a service account also revokes its tokens and deletes its token secrets.
for kind in clusterrolebinding rolebinding serviceaccount; do
  managed=$(kubectl get "$kind" -A -l "$label_key=$state_id" \
    -o go-template="{{range .items}}$kind/{{with .metadata.namespace}}{{.}}{{end}}/{{.metadata.name}}{{\"\\n\"}}{{end}}")
  printf '%s\n' "$managed" | while IFS=/ read -r object_kind namespace name; do
    [ -n "$object_kind" ] || continue
    if printf '%s\n' "$desired" | grep -Fx "$object_kind/$namespace/$name" >/dev/null; then
      continue
    fi
    # Names come from the cluster: after "--" kubectl cannot read them as flags.
    set -- -- "$object_kind" "$name"
    [ -z "$namespace" ] || set -- -n "$namespace" "$@"
    kubectl delete --ignore-not-found "$@" </dev/null
  done
done
