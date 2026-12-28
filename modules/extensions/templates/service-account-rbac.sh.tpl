# Runs with sh on the operator and with bash in local mode.
set -e

sa_name='${sa_name}'
sa_namespace='${sa_namespace}'

binding_fail() {
  echo "service-account: $1 Fix service_accounts, or delete the binding so that the next apply creates it again." >&2
  exit 1
}

# An existing binding is validated and never rewritten: it can belong to another manager.
check_binding() {
  local description=$1 expected_role=$2 actual
  shift 2
  actual=$(kubectl get "$@" -o go-template='{{.roleRef.kind}}/{{.roleRef.name}}{{"\n"}}{{range .subjects}}{{.kind}}/{{.namespace}}/{{.name}}{{"\n"}}{{end}}')
  [ "$(printf '%s\n' "$actual" | head -n 1)" = "$expected_role" ] \
    || binding_fail "$description: roleRef differs from $expected_role."
  printf '%s\n' "$actual" | tail -n +2 | grep -Fx "ServiceAccount/$sa_namespace/$sa_name" >/dev/null \
    || binding_fail "$description: subject ServiceAccount $sa_namespace/$sa_name not found."
}

# The last get accepts an object created meanwhile by another entry of service_accounts.
kubectl get namespace "$sa_namespace" >/dev/null 2>&1 \
  || kubectl create namespace "$sa_namespace" \
  || kubectl get namespace "$sa_namespace" >/dev/null
kubectl get serviceaccount -n "$sa_namespace" "$sa_name" >/dev/null 2>&1 \
  || kubectl create serviceaccount -n "$sa_namespace" "$sa_name" \
  || kubectl get serviceaccount -n "$sa_namespace" "$sa_name" >/dev/null

%{ if cluster_role_binding != "none" ~}
if kubectl get clusterrolebinding '${cluster_role_binding}' >/dev/null 2>&1; then
  check_binding 'ClusterRoleBinding ${cluster_role_binding}' 'ClusterRole/${cluster_role}' clusterrolebinding '${cluster_role_binding}'
else
  kubectl create clusterrolebinding '${cluster_role_binding}' --clusterrole='${cluster_role}' --serviceaccount="$sa_namespace:$sa_name"
fi

%{ endif ~}
%{ if role_binding != "none" ~}
if kubectl get rolebinding -n "$sa_namespace" '${role_binding}' >/dev/null 2>&1; then
%{ if role != "" ~}
  check_binding 'RoleBinding ${role_binding}' 'Role/${role}' rolebinding -n "$sa_namespace" '${role_binding}'
else
  kubectl create rolebinding -n "$sa_namespace" '${role_binding}' --role='${role}' --serviceaccount="$sa_namespace:$sa_name"
%{ else ~}
  check_binding 'RoleBinding ${role_binding}' 'ClusterRole/${cluster_role}' rolebinding -n "$sa_namespace" '${role_binding}'
else
  kubectl create rolebinding -n "$sa_namespace" '${role_binding}' --clusterrole='${cluster_role}' --serviceaccount="$sa_namespace:$sa_name"
%{ endif ~}
fi

%{ endif ~}
