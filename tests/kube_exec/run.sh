#!/usr/bin/env bash
# Tests without a cluster: simulated oci, kubectl and helm in PATH record arguments and answer per case.
# They never reach OCI or a cluster: the run aborts if a real CLI would be used.
# Usage: tests/kube_exec/run.sh [--render-only DIR | --rendered DIR | --hashes]
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
STUBS="$ROOT/tests/kube_exec/stubs"
SCRIPT="$ROOT/scripts/kube-exec.sh"
BASH_BIN=${BASH_BIN:-$BASH}
MODE=${1:-}
RENDER_DIR=${2:-}
WORK=$(mktemp -d)

kill_tree() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$child"; done
  kill -9 "$1" 2>/dev/null
}

# A hung case must not hold the run forever.
(
  sleep "${KUBE_EXEC_TEST_TIMEOUT:-300}"
  echo "FAIL watchdog: run exceeded the time limit" >&2
  kill -TERM $$
) &
watchdog=$!
disown "$watchdog"
trap 'kill_tree "$watchdog"; rm -rf "$WORK"' EXIT
trap 'exit 124' TERM

export BASH_BIN SCRIPT
export KUBE_EXEC_API_WAIT_SECONDS=2 KUBE_EXEC_API_WAIT_INTERVAL=1 KUBE_EXEC_AUTH_WAIT_SECONDS=1
export KUBE_EXEC_TOKEN_WAIT_SECONDS=2 KUBE_EXEC_TOKEN_WAIT_INTERVAL=1
export PATH="$STUBS:$PATH"

# Second barrier: a real CLI reached by mistake finds no credential and no cluster.
unset OCI_CLI_PROFILE OCI_CLI_AUTH OCI_CLI_RC_FILE KUBE_EXEC_OCI_PROFILE KUBE_EXEC_SERVER KUBE_EXEC_CA KUBE_EXEC_TOKEN
export OCI_CLI_CONFIG_FILE=/nonexistent/oci-config KUBECONFIG=/nonexistent/kubeconfig
for tool in oci kubectl helm; do
  if [ "$(type -P "$tool")" != "$STUBS/$tool" ]; then
    echo "abort: $tool does not resolve to the simulated CLI" >&2
    exit 2
  fi
done

ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; }
check() { # description, command...
  local description=$1
  shift
  if "$@"; then ok "$description"; else ko "$description"; fi
}
no() { ! "$@"; }
called() { grep -Fq -- "$1" "$STUB_DIR/calls"; }
called_line() { grep -Fn -- "$1" "$STUB_DIR/calls" | tail -n 1 | cut -d: -f1; }
writes() { grep -E '^kubectl (create|apply|patch|annotate|label|delete|replace)' "$STUB_DIR/calls" | grep -vc 'dry-run'; }

reset() {
  STUB_DIR="$WORK/stub.$RANDOM$RANDOM"
  export STUB_DIR
  mkdir -p "$STUB_DIR/objects" "$STUB_DIR/cwd"
  : >"$STUB_DIR/calls"
}

kube_exec() { "$BASH_BIN" "$SCRIPT" ocid1.cluster.test sa-saopaulo-1 PRIVATE_ENDPOINT "$1"; }
kubeconfig_removed() { [ ! -e "$(cat "$STUB_DIR/kubeconfig_path")" ]; }

# ---------------------------------------------------------------- kube-exec.sh
test_kube_exec() {
  local out rc

  reset
  out=$(kube_exec 'printf "%s|%s" "a b" "c'\''d"' | tail -n 1) rc=$?
  check "script: success returns 0" [ "$rc" -eq 0 ]
  check "script: quotes and spaces preserved" [ "$out" = "a b|c'd" ]
  check "script: kubeconfig removed after success" kubeconfig_removed
  check "script: --file points to a temporary kubeconfig" called "--file $(dirname "$(cat "$STUB_DIR/kubeconfig_path")")/kubeconfig"
  check "script: explicit region and endpoint" called "--region sa-saopaulo-1 --file"
  check "script: oci has timeouts" called "oci --connection-timeout 10 --read-timeout 60 ce cluster create-kubeconfig"
  check "script: kubectl has request timeout" called "kubectl --request-timeout=10s get --raw /version"

  reset
  kube_exec 'kubectl get --no-headers nodes; exit 37' >/dev/null
  rc=$?
  check "script: exit code propagated" [ "$rc" -eq 37 ]
  check "script: kubeconfig removed after failure" kubeconfig_removed

  reset
  kube_exec 'false
echo must-not-run' >"$STUB_DIR/out" 2>&1
  rc=$?
  check "script: multi-line command stops at first failure" [ "$rc" -ne 0 ]
  check "script: following lines do not run" no grep -q must-not-run "$STUB_DIR/out"

  reset
  touch "$STUB_DIR/oci_fails"
  kube_exec 'touch "$STUB_DIR/ran"' >/dev/null 2>"$STUB_DIR/err"
  rc=$?
  check "script: oci failure fails" [ "$rc" -ne 0 ]
  check "script: oci failure runs nothing" [ ! -e "$STUB_DIR/ran" ]

  reset
  touch "$STUB_DIR/api_down"
  kube_exec 'touch "$STUB_DIR/ran"' >/dev/null 2>"$STUB_DIR/err"
  rc=$?
  check "script: API unavailable until deadline fails" [ "$rc" -ne 0 ]
  check "script: API error cites route and credential" grep -q 'control_plane_allowed_cidrs' "$STUB_DIR/err"
  check "script: API unavailable runs nothing" [ ! -e "$STUB_DIR/ran" ]

  reset
  echo no >"$STUB_DIR/can_i"
  kube_exec 'touch "$STUB_DIR/ran"' >/dev/null 2>"$STUB_DIR/err"
  rc=$?
  check "script: can-i = no fails" [ "$rc" -ne 0 ]
  check "script: can-i = no runs nothing" [ ! -e "$STUB_DIR/ran" ]
  check "script: kubeconfig removed after can-i = no" kubeconfig_removed

  reset
  OCI_CLI_PROFILE=from-env OCI_CLI_AUTH=security_token kube_exec 'true' >"$STUB_DIR/out" 2>&1
  check "script: profile from environment is printed" grep -q 'OCI profile from-env, auth security_token' "$STUB_DIR/out"
  mkdir -p "$WORK/home/.oci"
  printf '[OCI_CLI_SETTINGS]\ndefault_profile=from-rc\n' >"$WORK/home/.oci/oci_cli_rc"
  reset
  HOME="$WORK/home" kube_exec 'true' >"$STUB_DIR/out" 2>&1
  check "script: default_profile of oci_cli_rc is printed" grep -q 'OCI profile from-rc, auth api_key' "$STUB_DIR/out"
  reset
  HOME="$WORK/empty-home" kube_exec 'true' >"$STUB_DIR/out" 2>&1
  check "script: DEFAULT is printed without configuration" grep -q 'OCI profile DEFAULT' "$STUB_DIR/out"
  reset
  OCI_CLI_PROFILE=from-env HOME="$WORK/home" bash -c 'touch "$STUB_DIR/oci_fails"; "$BASH_BIN" "$SCRIPT" c r PRIVATE_ENDPOINT true' >/dev/null 2>"$STUB_DIR/err"
  check "script: error names the profile" grep -q 'profile from-env' "$STUB_DIR/err"

  local partial="$WORK/partial"
  mkdir -p "$partial"
  ln -sf "$STUBS/oci" "$partial/oci"
  ln -sf "$(command -v bash)" "$partial/bash"
  reset
  PATH="$partial:/usr/bin:/bin" kube_exec 'true' >/dev/null 2>"$STUB_DIR/err"
  rc=$?
  check "script: missing tool fails" [ "$rc" -ne 0 ]
  check "script: missing tool is named" grep -q 'kubectl not found' "$STUB_DIR/err"
  check "script: missing tool does not call oci" no called "create-kubeconfig"

  ln -sf "$STUBS/kubectl" "$partial/kubectl"
  reset
  PATH="$partial:/usr/bin:/bin" kube_exec 'true' >/dev/null 2>&1
  check "script: helm not required when unused" [ "$?" -eq 0 ]
  reset
  PATH="$partial:/usr/bin:/bin" kube_exec 'helm upgrade' >/dev/null 2>"$STUB_DIR/err"
  check "script: helm required when used" grep -q 'helm not found' "$STUB_DIR/err"
}

test_kube_exec_auth() {
  local rc partial="$WORK/no-oci"

  reset
  kube_exec 'kubectl get --no-headers nodes' >/dev/null 2>&1
  check "profile: default passes no flag" no grep -Eq -- '--profile|--with-auth-context' "$STUB_DIR/calls"
  reset
  KUBE_EXEC_OCI_PROFILE=custom kube_exec 'kubectl get --no-headers nodes' >"$STUB_DIR/out" 2>&1
  check "profile: create-kubeconfig receives it" called "--profile custom --with-auth-context"
  check "profile: kubeconfig exec contains it" grep -q -- '--profile custom' "$STUB_DIR/kubeconfig_copy"
  check "profile: it is printed" grep -q 'OCI profile custom' "$STUB_DIR/out"

  mkdir -p "$partial"
  ln -sf "$STUBS/kubectl" "$partial/kubectl"
  ln -sf "$(command -v bash)" "$partial/bash"
  export KUBE_EXEC_SERVER=https://10.0.0.1:6443 KUBE_EXEC_CA=c3ludGhldGljLWNh

  reset
  KUBE_EXEC_TOKEN=synthetic-token PATH="$partial:/usr/bin:/bin" kube_exec 'kubectl get --no-headers nodes; exit 37' >"$STUB_DIR/out" 2>&1
  rc=$?
  check "token: runs without oci in PATH and propagates the exit code" [ "$rc" -eq 37 ]
  check "token: oci not called" no called "oci "
  check "token: kubeconfig has server, CA and token" [ "$(grep -Ec 'server: https://10.0.0.1:6443|certificate-authority-data: c3ludGhldGljLWNh|token: synthetic-token' "$STUB_DIR/kubeconfig_copy")" -eq 3 ]
  check "token: kubeconfig mode 0600" grep -q -- '-rw-------' "$STUB_DIR/kubeconfig_mode"
  check "token: kubeconfig removed" kubeconfig_removed
  check "token: absent from arguments" no called "synthetic-token"
  check "token: absent from output" no grep -q synthetic-token "$STUB_DIR/out"
  check "token: absent from the environment of the command" [ ! -e "$STUB_DIR/token_in_environment" ]

  reset
  KUBE_EXEC_TOKEN=synthetic-token PATH="$partial:/usr/bin:/bin" kube_exec 'oci secrets get' >/dev/null 2>"$STUB_DIR/err"
  check "token: oci still required by a command that uses it" grep -q 'oci not found' "$STUB_DIR/err"

  reset
  KUBE_EXEC_SERVER='' KUBE_EXEC_TOKEN=synthetic-token kube_exec 'touch "$STUB_DIR/ran"' >/dev/null 2>"$STUB_DIR/err"
  check "token: empty server fails" grep -q 'empty API server or CA' "$STUB_DIR/err"
  check "token: empty server runs nothing" [ ! -e "$STUB_DIR/ran" ]

  reset
  touch "$STUB_DIR/unauthorized"
  KUBE_EXEC_API_WAIT_SECONDS=30 KUBE_EXEC_TOKEN=synthetic-token kube_exec true >/dev/null 2>"$STUB_DIR/err"
  check "token: rejected token cites -replace" grep -q -- '-replace=' "$STUB_DIR/err"
  unset KUBE_EXEC_SERVER KUBE_EXEC_CA
}

# ---------------------------------------------------------------- rendered templates
render() { # template path, output file, HCL object with the template variables
  local dir
  if [ "$MODE" = "--rendered" ]; then
    cp "$RENDER_DIR/$(basename "$2")" "$2"
    return
  fi
  dir=$(mktemp -d "$WORK/render.XXXXXX")
  cat >"$dir/main.tf" <<HCL
output "r" { value = templatefile("$1", $3) }
HCL
  (cd "$dir" && terraform init -input=false -no-color >/dev/null && terraform apply -auto-approve -input=false -no-color >/dev/null \
    && terraform output -raw r) >"$2"
  if [ "$MODE" = "--render-only" ]; then
    cp "$2" "$RENDER_DIR/"
  elif command -v shellcheck >/dev/null 2>&1; then
    case "$2" in
      *) check "shellcheck: rendered $(basename "$2")" shellcheck -s bash -S warning "$2" ;;
    esac
  fi
}

run_rendered() { # rendered file
  (cd "$STUB_DIR/cwd" && kube_exec "$(cat "$1")")
}

sa_setup_existing() {
  : >"$STUB_DIR/objects/namespace"
  : >"$STUB_DIR/objects/serviceaccount"
  printf 'ClusterRole/cluster-admin\nServiceAccount/kube-system/crb-sa\n' >"$STUB_DIR/objects/clusterrolebinding"
  : >"$STUB_DIR/objects/secret"
  echo kubernetes.io/service-account-token >"$STUB_DIR/secret_type"
  echo crb-sa >"$STUB_DIR/secret_sa"
  echo synthetic-sa-token >"$STUB_DIR/token"
}

test_service_account() {
  local tpl="$WORK/sa.sh" rb_tpl="$WORK/sa_rb.sh" token_file="token/sa-token" rc
  local rbac="$ROOT/modules/extensions/templates/service-account-rbac.sh.tpl" local_tpl="$ROOT/modules/extensions/templates/service-account-local.sh.tpl"
  local crb_vars='{sa_name="crb-sa", sa_namespace="kube-system", cluster_role="cluster-admin", cluster_role_binding="crb-sa-crb", role="", role_binding="none"}'
  local rb_vars='{sa_name="rb-sa", sa_namespace="apps", cluster_role="view", cluster_role_binding="none", role="reader", role_binding="rb-sa-rb"}'
  render "$local_tpl" "$tpl" "{rbac_script=templatefile(\"$rbac\", $crb_vars), secret_name=\"crb-sa-token-secret\", token_file=\"$token_file\"}"
  render "$local_tpl" "$rb_tpl" "{rbac_script=templatefile(\"$rbac\", $rb_vars), secret_name=\"rb-sa-token-secret\", token_file=\"$token_file\"}"
  render "$rbac" "$WORK/sa_ssh.sh" "$crb_vars"
  render "$rbac" "$WORK/sa_ssh_rb.sh" "$rb_vars"

  reset
  echo synthetic-sa-token >"$STUB_DIR/token"
  run_rendered "$tpl" >"$STUB_DIR/out" 2>&1
  rc=$?
  check "sa: missing objects are created" [ "$rc" -eq 0 ]
  check "sa: CRB created" called "kubectl create clusterrolebinding crb-sa-crb --clusterrole=cluster-admin --serviceaccount=kube-system:crb-sa"
  check "sa: secret created with type and annotation" grep -q 'kubernetes.io/service-account.name: crb-sa' "$STUB_DIR/created_secret"
  check "sa: token file written" grep -q synthetic-sa-token "$STUB_DIR/cwd/$token_file"
  check "sa: token file mode 0600" [ -n "$(find "$STUB_DIR/cwd/$token_file" -perm 600)" ]
  check "sa: token not printed" no grep -q synthetic-sa-token "$STUB_DIR/out"
  check "sa: no temporary left behind" [ -z "$(find "$STUB_DIR/cwd/token" -name '.sa-token.*')" ]

  reset
  sa_setup_existing
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "sa: existing and correct objects pass" [ "$rc" -eq 0 ]
  check "sa: existing objects get no write" [ "$(writes)" -eq 0 ]

  reset
  sa_setup_existing
  printf 'ClusterRole/view\nServiceAccount/kube-system/crb-sa\n' >"$STUB_DIR/objects/clusterrolebinding"
  run_rendered "$tpl" >/dev/null 2>"$STUB_DIR/err"
  rc=$?
  check "sa: divergent roleRef fails" [ "$rc" -ne 0 ]
  check "sa: divergent roleRef gets no write" [ "$(writes)" -eq 0 ]
  check "sa: divergent roleRef publishes no file" [ ! -e "$STUB_DIR/cwd/$token_file" ]

  reset
  sa_setup_existing
  printf 'ClusterRole/cluster-admin\nServiceAccount/other/crb-sa\n' >"$STUB_DIR/objects/clusterrolebinding"
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "sa: divergent subject fails" [ "$rc" -ne 0 ]

  reset
  sa_setup_existing
  echo Opaque >"$STUB_DIR/secret_type"
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "sa: wrong secret type fails" [ "$rc" -ne 0 ]

  reset
  sa_setup_existing
  echo other-sa >"$STUB_DIR/secret_sa"
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "sa: wrong secret annotation fails" [ "$rc" -ne 0 ]

  reset
  sa_setup_existing
  echo 1 >"$STUB_DIR/token_after"
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "sa: slow token is awaited" [ "$rc" -eq 0 ]
  check "sa: slow token is written" grep -q synthetic-sa-token "$STUB_DIR/cwd/$token_file"

  reset
  sa_setup_existing
  rm -f "$STUB_DIR/token"
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "sa: token never arriving fails" [ "$rc" -ne 0 ]
  check "sa: token never arriving publishes no file" [ ! -e "$STUB_DIR/cwd/$token_file" ]

  reset
  echo synthetic-sa-token >"$STUB_DIR/token"
  run_rendered "$rb_tpl" >/dev/null 2>&1
  rc=$?
  check "sa: role binding created" [ "$rc" -eq 0 ]
  check "sa: role binding uses --role" called "kubectl create rolebinding -n apps rb-sa-rb --role=reader --serviceaccount=apps:rb-sa"

  # Same script over SSH, where remote-exec runs it with the sh of the operator.
  local sh
  for sh in /bin/sh /bin/dash; do
    [ -x "$sh" ] || continue
    reset
    "$sh" "$WORK/sa_ssh.sh" >/dev/null 2>&1
    rc=$?
    check "sa ssh $sh: missing objects are created" [ "$rc" -eq 0 ]
    check "sa ssh $sh: CRB created" called "kubectl create clusterrolebinding crb-sa-crb --clusterrole=cluster-admin --serviceaccount=kube-system:crb-sa"

    reset
    sa_setup_existing
    "$sh" "$WORK/sa_ssh.sh" >/dev/null 2>&1
    rc=$?
    check "sa ssh $sh: existing and correct objects pass" [ "$rc" -eq 0 ]
    check "sa ssh $sh: existing objects get no write" [ "$(writes)" -eq 0 ]

    reset
    sa_setup_existing
    printf 'ClusterRole/view\nServiceAccount/kube-system/crb-sa\n' >"$STUB_DIR/objects/clusterrolebinding"
    "$sh" "$WORK/sa_ssh.sh" >/dev/null 2>"$STUB_DIR/err"
    rc=$?
    check "sa ssh $sh: divergent CRB role fails" [ "$rc" -ne 0 ]
    check "sa ssh $sh: divergent CRB role is reported" grep -q 'roleRef differs from ClusterRole/cluster-admin' "$STUB_DIR/err"
    check "sa ssh $sh: divergent CRB gets no write" [ "$(writes)" -eq 0 ]

    reset
    sa_setup_existing
    printf 'ClusterRole/cluster-admin\nServiceAccount/other/crb-sa\n' >"$STUB_DIR/objects/clusterrolebinding"
    "$sh" "$WORK/sa_ssh.sh" >/dev/null 2>&1
    rc=$?
    check "sa ssh $sh: divergent CRB subject fails" [ "$rc" -ne 0 ]

    reset
    sa_setup_existing
    printf 'Role/other\nServiceAccount/apps/rb-sa\n' >"$STUB_DIR/objects/rolebinding"
    "$sh" "$WORK/sa_ssh_rb.sh" >/dev/null 2>&1
    rc=$?
    check "sa ssh $sh: divergent RB role fails" [ "$rc" -ne 0 ]
  done
}

test_service_account_prune() {
  local tpl="$WORK/sa_prune.sh" empty_tpl="$WORK/sa_prune_empty.sh" path="$ROOT/modules/extensions/templates/service-account-prune.sh.tpl" rc sh
  render "$path" "$tpl" '{label_key="terraform-oci-oke/state-id", state_id="abcdef", desired="clusterrolebinding//crb-sa-crb\nserviceaccount/kube-system/crb-sa"}'
  render "$path" "$empty_tpl" '{label_key="terraform-oci-oke/state-id", state_id="abcdef", desired=""}'

  for sh in /bin/sh /bin/dash "$BASH_BIN"; do
    [ -x "$sh" ] || continue
    reset
    printf '%s\n' clusterrolebinding//crb-sa-crb clusterrolebinding//old-crb rolebinding/apps/--all \
      serviceaccount/kube-system/crb-sa serviceaccount/apps/crb-sa >"$STUB_DIR/managed"
    "$sh" "$tpl" >/dev/null 2>&1
    rc=$?
    check "prune $sh: succeeds" [ "$rc" -eq 0 ]
    check "prune $sh: kept objects are labelled" called "kubectl label -n kube-system -- serviceaccount crb-sa terraform-oci-oke/state-id=abcdef"
    check "prune $sh: kept cluster binding is labelled" called "kubectl label -- clusterrolebinding crb-sa-crb terraform-oci-oke/state-id=abcdef"
    check "prune $sh: only what left the configuration is deleted" [ "$(grep '^kubectl delete' "$STUB_DIR/calls" | tr '\n' ';')" = \
      "kubectl delete --ignore-not-found -- clusterrolebinding old-crb;kubectl delete --ignore-not-found -n apps -- rolebinding --all;kubectl delete --ignore-not-found -n apps -- serviceaccount crb-sa;" ]
    check "prune $sh: lists only objects of this state" [ "$(grep -c -- '-A -l terraform-oci-oke/state-id=abcdef' "$STUB_DIR/calls")" -eq 3 ]

    : >"$STUB_DIR/delete_fails"
    "$sh" "$tpl" >/dev/null 2>&1
    rc=$?
    check "prune $sh: failed deletion fails" [ "$rc" -ne 0 ]

    reset
    : >"$STUB_DIR/list_fails"
    "$sh" "$tpl" >/dev/null 2>&1
    rc=$?
    check "prune $sh: failed listing fails" [ "$rc" -ne 0 ]
    check "prune $sh: failed listing deletes nothing" no called "kubectl delete"

    reset
    echo other-state >"$STUB_DIR/owner"
    "$sh" "$tpl" >/dev/null 2>"$STUB_DIR/err"
    rc=$?
    check "prune $sh: object of another state is accepted" [ "$rc" -eq 0 ]
    check "prune $sh: object of another state is not relabelled" no called "kubectl label"
    check "prune $sh: object of another state is reported" grep -q 'managed by state other-state' "$STUB_DIR/err"

    reset
    echo serviceaccount/kube-system/crb-sa >"$STUB_DIR/managed"
    "$sh" "$empty_tpl" >/dev/null 2>&1
    check "prune $sh: empty configuration deletes every managed object" called "kubectl delete --ignore-not-found -n kube-system -- serviceaccount crb-sa"
  done
}

test_remove_addons() {
  local tpl="$WORK/addon.sh" rc
  render "$ROOT/modules/cluster-addons/templates/remove-addon-local.sh.tpl" "$tpl" \
    '{addon_name="Flannel", cluster_id="ocid1.cluster.test", region="sa-saopaulo-1", oci_profile="", disable_command="oci ce cluster disable-addon --addon-name Flannel --cluster-id ocid1.cluster.test --is-remove-existing-add-on true --force", custom_commands="kubectl delete ds custom"}'

  reset
  printf '["CoreDNS","Flannel"]\n' >"$STUB_DIR/addons"
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "addon: listed addon is removed" [ "$rc" -eq 0 ]
  check "addon: disable-addon has explicit region" called "--force --region sa-saopaulo-1"
  check "addon: custom command runs" called "kubectl delete ds custom"
  check "addon: default passes no profile" no called "--profile"

  render "$ROOT/modules/cluster-addons/templates/remove-addon-local.sh.tpl" "$WORK/addon_profile.sh" \
    '{addon_name="Flannel", cluster_id="ocid1.cluster.test", region="sa-saopaulo-1", oci_profile="custom", disable_command="oci ce cluster disable-addon --addon-name Flannel", custom_commands="kubectl delete ds custom"}'
  reset
  printf '["Flannel"]\n' >"$STUB_DIR/addons"
  KUBE_EXEC_OCI_PROFILE=custom run_rendered "$WORK/addon_profile.sh" >/dev/null 2>&1
  check "addon: every oci call receives the profile" [ "$(grep -c '^oci' "$STUB_DIR/calls")" -eq "$(grep -c '^oci.*--profile custom' "$STUB_DIR/calls")" ]
  check "addon: disable-addon and custom command run with a profile" [ "$(grep -Ec 'disable-addon|kubectl delete ds custom' "$STUB_DIR/calls")" -eq 2 ]

  reset
  printf '["CoreDNS"]\n' >"$STUB_DIR/addons"
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "addon: absent addon is skipped" [ "$rc" -eq 0 ]
  check "addon: absent addon has no disable-addon" no called "disable-addon"
  check "addon: absent addon has no custom command" no called "kubectl delete ds custom"

  reset
  touch "$STUB_DIR/list_addons_fails"
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "addon: list-addons error fails" [ "$rc" -ne 0 ]
  check "addon: list-addons error has no disable-addon" no called "disable-addon"

  reset
  printf '["Flannel"]\n' >"$STUB_DIR/addons"
  touch "$STUB_DIR/disable_addon_fails"
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "addon: disable-addon error fails" [ "$rc" -ne 0 ]
  check "addon: disable-addon error skips custom command" no called "kubectl delete ds custom"
}

with_deadline() { # seconds, command...; fails if the command is still running at the deadline
  local seconds=$1 pid elapsed=0
  shift
  "$@" &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$elapsed" -ge "$seconds" ]; then
      kill_tree "$pid"
      wait "$pid" 2>/dev/null
      return 124
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  wait "$pid"
}

test_await_node() {
  local one="$WORK/await_one.sh" all="$WORK/await_all.sh" rc
  render "$ROOT/modules/utilities/resources/await_node_readiness.tpl.sh" "$one" '{await_node_readiness="one", expected_node_count=2}'
  render "$ROOT/modules/utilities/resources/await_node_readiness.tpl.sh" "$all" '{await_node_readiness="all", expected_node_count=2}'

  reset
  printf 'n1 Ready <none> 1d v1\nn2 NotReady <none> 1d v1\n' >"$STUB_DIR/nodes"
  with_deadline 15 run_rendered "$one" >/dev/null 2>&1
  rc=$?
  check "await: 'one' ends outside the home directory" [ "$rc" -eq 0 ]
  check "await: no state left in cwd" [ -z "$(ls -A "$STUB_DIR/cwd")" ]

  reset
  printf 'n1 Ready <none> 1d v1\nn2 Ready,SchedulingDisabled <none> 1d v1\n' >"$STUB_DIR/nodes"
  with_deadline 15 run_rendered "$all" >/dev/null 2>&1
  rc=$?
  check "await: 'all' ends outside the home directory" [ "$rc" -eq 0 ]

  reset
  printf 'n1 NotReady <none> 1d v1\n' >"$STUB_DIR/nodes"
  with_deadline 4 run_rendered "$one" >/dev/null 2>&1
  rc=$?
  check "await: keeps waiting with no ready node" [ "$rc" -eq 124 ]
}

test_ocir() {
  local tpl="$WORK/ocir.sh" rc password='synthetic"pass\word' expected
  render "$ROOT/modules/utilities/resources/ocir_secret.tpl.sh" "$tpl" \
    '{email_address="a@example.com", registry="sa-saopaulo-1.ocir.io", region="sa-saopaulo-1", oci_profile="", secret_id="ocid1.vaultsecret.test", secret_name="ocirsecret", secret_namespace="default", username="tenancy/user"}'

  reset
  printf '%s' "$password" >"$STUB_DIR/ocir_password"
  run_rendered "$tpl" >"$STUB_DIR/out" 2>&1
  rc=$?
  expected=$(printf '%s:%s' 'tenancy/user' "$password" | base64 | tr -d '\n')
  check "ocir: secret created" [ "$rc" -eq 0 ]
  check "ocir: default passes no profile" no called "--profile"
  check "ocir: generic secret with dockerconfigjson type" called "--type=kubernetes.io/dockerconfigjson"
  check "ocir: username correct in the config" grep -Fq '"username":"tenancy/user"' "$STUB_DIR/dockerconfig"
  check "ocir: auth holds user and password" grep -Fq "\"auth\":\"$expected\"" "$STUB_DIR/dockerconfig"
  check "ocir: registry correct in the config" grep -Fq '"sa-saopaulo-1.ocir.io"' "$STUB_DIR/dockerconfig"
  check "ocir: password absent from arguments" no grep -Fq "$password" "$STUB_DIR/calls"
  check "ocir: base64 auth absent from arguments" no grep -Fq "$expected" "$STUB_DIR/calls"
  check "ocir: password absent from output" no grep -Fq "$password" "$STUB_DIR/out"
  check "ocir: temporary file removed after success" [ ! -e "$(cat "$STUB_DIR/dockerconfig_path")" ]

  reset
  printf '%s' "$password" >"$STUB_DIR/ocir_password"
  touch "$STUB_DIR/apply_fails"
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "ocir: apply failure fails" [ "$rc" -ne 0 ]
  check "ocir: temporary file removed after failure" [ ! -e "$(cat "$STUB_DIR/dockerconfig_path" 2>/dev/null || echo /nonexistent)" ]

  reset
  touch "$STUB_DIR/secret_fails"
  run_rendered "$tpl" >/dev/null 2>&1
  rc=$?
  check "ocir: vault failure fails" [ "$rc" -ne 0 ]
  check "ocir: vault failure creates no secret" no called "create secret"

  render "$ROOT/modules/utilities/resources/ocir_secret.tpl.sh" "$WORK/ocir_profile.sh" \
    '{email_address="a@example.com", registry="r", region="sa-saopaulo-1", oci_profile="custom", secret_id="ocid1.vaultsecret.test", secret_name="ocirsecret", secret_namespace="default", username="tenancy/user"}'
  reset
  printf '%s' "$password" >"$STUB_DIR/ocir_password"
  run_rendered "$WORK/ocir_profile.sh" >/dev/null 2>&1
  check "ocir: secret-bundle receives the profile" called "--region sa-saopaulo-1 --profile custom --secret-id"
}

# ---------------------------------------------------------------- module against the simulated CLIs
test_module() {
  local dir="$WORK/module" y=".terraform/oke-exec" rc
  mkdir -p "$dir/tests"
  cp -R "$ROOT/modules/extensions/." "$dir/"
  cp "$ROOT/tests/kube_exec/extensions.tftest.hcl" "$dir/tests/"
  reset
  echo synthetic-sa-token >"$STUB_DIR/token"
  terraform -chdir="$dir" init -input=false -no-color >/dev/null || { ko "module: init"; return; }
  TF_VAR_kube_exec_script="$SCRIPT" terraform -chdir="$dir" test -no-color >"$WORK/tftest.log" 2>&1
  rc=$?
  check "module: terraform test passes" [ "$rc" -eq 0 ]
  [ "$rc" -eq 0 ] || cat "$WORK/tftest.log"

  y="$y/$(printf '%s' ocid1.cluster.test | shasum -a 256 | cut -c1-16)/yaml"
  local server="kubectl apply --force-conflicts=true --server-side -f $y"
  check "cmd: argocd namespace" called "kubectl create ns argocd --dry-run=client"
  check "cmd: argocd" called "$server/argocd.yaml"
  check "cmd: cluster_autoscaler" called "kubectl apply -f $y/cluster_autoscaler.yaml"
  check "cmd: dcgm_exporter crds" called "$server/dcgm_exporter.crds.yaml"
  check "cmd: dcgm_exporter manifest" called "$server/dcgm_exporter.manifest.yaml"
  check "cmd: gatekeeper" called "$server/gatekeeper.yaml"
  check "cmd: karpenter" called "$server/karpenter.yaml"
  check "cmd: metrics_server" called "$server/metrics_server.manifest.yaml"
  check "cmd: mpi_operator" called "kubectl apply -f $y/mpi-operator.manifest.yaml"
  check "cmd: multus" called "kubectl apply -f $y/multus.manifest.yaml"
  check "cmd: prometheus crds" called "$server/prometheus.crds.yaml"
  check "cmd: prometheus manifest" called "$server/prometheus.manifest.yaml"
  check "cmd: rdma_cni_plugin" called "kubectl apply -f $y/rdma-cni-daemonset.yaml"
  check "cmd: sriov_cni_plugin" called "kubectl apply -f $y/sriov_cni_plugin-manifest.yaml"
  check "cmd: sriov_device_plugin" called "kubectl apply -f $y/sriov_device_plugin-manifest.yaml"
  check "cmd: whereabouts" called "kubectl apply -f $y/whereabouts.ippools.crd.yaml -f $y/whereabouts.overlap_res.crd.yaml -f $y/whereabouts.manifest.yaml"
  check "cmd: cilium crds" called "kubectl apply -n cilium-ns --force-conflicts=true --server-side -f $y/cilium.crds.yaml"
  check "cmd: cilium helm" called "helm upgrade --install cilium cilium --repo https://helm.cilium.io --version 1.16.3 --namespace cilium-ns --create-namespace --skip-crds -f $y/cilium.values-override.yaml"
  check "cmd: no systemd-cat wrapper" no called "systemd-cat"

  local prom crds helm_line sa_line
  prom=$(called_line "$server/prometheus.manifest.yaml")
  crds=$(called_line "cilium.crds.yaml")
  helm_line=$(called_line "helm upgrade")
  sa_line=$(called_line "kubectl create serviceaccount")
  check "order: prometheus before cilium" [ "$prom" -lt "$crds" ]
  check "order: cilium crds before helm" [ "$crds" -lt "$helm_line" ]
  check "order: service account before the extensions" [ "$sa_line" -lt "$(grep -nE 'kubectl (apply|create ns)' "$STUB_DIR/calls" | head -n 1 | cut -d: -f1)" ]
  check "module: oci only called by the service account bootstrap and prune" [ "$(grep -c '^oci' "$STUB_DIR/calls")" -eq 2 ]

  local token
  token=$(find "$dir/.terraform/oke-sa-tokens" -name 'crb-sa-kube-system.txt')
  check "module: token isolated by cluster hash" [ -n "$token" ]
}

tf() { terraform -chdir="$MODULE_DIR" "$@" -input=false -no-color; }
module_token() { terraform -chdir="$MODULE_DIR" output -json service_account_tokens | grep -F "\"$1\"" >/dev/null; }

# Real state across runs, with every extension disabled: what terraform test cannot cover.
test_token_state() {
  local rc
  MODULE_DIR="$WORK/state"
  mkdir -p "$MODULE_DIR"
  cp -R "$ROOT/modules/extensions/." "$MODULE_DIR/"
  rm -rf "$MODULE_DIR/.terraform"
  awk '/^variables \{/ {on = 1; next} on && /^\}/ {exit} on' "$ROOT/tests/kube_exec/extensions.tftest.hcl" \
    | sed -E 's/^(  [a-z_]+_install +=) true/\1 false/' >"$MODULE_DIR/terraform.tfvars"
  export TF_VAR_kube_exec_script="$SCRIPT"
  reset
  echo synthetic-token-one >"$STUB_DIR/token"
  tf init >/dev/null || { ko "state: init"; return; }
  tf apply -auto-approve >"$WORK/state.log" 2>&1
  check "state: first apply" [ "$?" -eq 0 ]
  check "state: output has the token" module_token synthetic-token-one
  check "state: the script is not printed" no grep -q 'secret_name=' "$WORK/state.log"

  rm -rf "$MODULE_DIR/.terraform/oke-sa-tokens"
  : >"$STUB_DIR/calls"
  local partial="$WORK/state-bin"
  mkdir -p "$partial"
  ln -sf "$(command -v terraform)" "$partial/terraform"
  ln -sf "$STUBS/kubectl" "$partial/kubectl"
  PATH="$partial:/usr/bin:/bin" tf plan -detailed-exitcode >>"$WORK/state.log" 2>&1
  rc=$?
  check "state: plan without the token file and without oci has no changes" [ "$rc" -eq 0 ]
  PATH="$partial:/usr/bin:/bin" tf apply -auto-approve >>"$WORK/state.log" 2>&1
  check "state: second apply runs nothing" [ ! -s "$STUB_DIR/calls" ]
  check "state: token kept" module_token synthetic-token-one

  sa_setup_existing
  echo synthetic-token-two >"$STUB_DIR/token"
  tf apply -auto-approve -replace='null_resource.service_account_local["crb"]' >>"$WORK/state.log" 2>&1
  check "state: -replace reads the new token" module_token synthetic-token-two
  tf plan -destroy >>"$WORK/state.log" 2>&1
  tf plan -var kube_exec_local=false >>"$WORK/state.log" 2>&1
  check "state: plan of the switch back to SSH" [ "$?" -eq 0 ]
  check "state: token absent from every plan and apply output" no grep -q synthetic-token "$WORK/state.log"

  # The bootstrap succeeds but its file disappears before the token is stored.
  printf '#!/usr/bin/env bash\nexit 0\n' >"$WORK/noop.sh"
  rm -rf "$MODULE_DIR/.terraform/oke-sa-tokens"
  TF_VAR_kube_exec_script="$WORK/noop.sh" tf apply -auto-approve -replace='null_resource.service_account_local["crb"]' >"$WORK/empty.log" 2>&1
  rc=$?
  check "state: empty token fails" [ "$rc" -ne 0 ]
  check "state: empty token cites -replace" grep -q -- "-replace=" "$WORK/empty.log"
}

test_root() {
  local dir="$WORK/root" rc
  mkdir -p "$dir/tests"
  (cd "$ROOT" && cp -R ./*.tf modules scripts "$dir/")
  cp "$ROOT/tests/kube_exec/root.tftest.hcl" "$dir/tests/"
  terraform -chdir="$dir" init -input=false -no-color >"$WORK/root.log" 2>&1 || { ko "root: init"; cat "$WORK/root.log"; return; }
  terraform -chdir="$dir" test -no-color >"$WORK/root.log" 2>&1
  rc=$?
  check "root: terraform test passes" [ "$rc" -eq 0 ]
  [ "$rc" -eq 0 ] || cat "$WORK/root.log"
}

# kube_exec_local.tf repeats the commands, files and triggers of the SSH resources of every extension.
upstream_hashes() {
  local file
  for file in "$ROOT"/modules/extensions/*.tf; do
    case "$(basename "$file")" in
      kube_exec_local.tf | outputs.tf | service_account.tf) continue ;;
    esac
    grep -q '^resource "null_resource"' "$file" || continue
    printf '%s  %s\n' "$(awk '/^resource "null_resource"/ {on = 1} on; /^}/ {on = 0}' "$file" | shasum -a 256 | cut -d' ' -f1)" "$(basename "$file")"
  done
}

test_upstream() {
  local changed loud
  loud=$(grep -rA1 --include='*.tf' 'provisioner "local-exec"' "$ROOT/modules" | grep -E '\.tf-' | grep -vE 'quiet +=')
  check "quiet: no local-exec prints its command" [ -z "$loud" ]
  changed=$(diff "$ROOT/tests/kube_exec/upstream.sha256" <(upstream_hashes))
  check "upstream: SSH resources of the extensions unchanged" [ -z "$changed" ]
  if [ -n "$changed" ]; then
    printf '%s\n' "$changed" | awk '/^[<>]/ {print "     review modules/extensions/kube_exec_local.tf against modules/extensions/" $3}' | sort -u
    echo "     then run: tests/kube_exec/run.sh --hashes >tests/kube_exec/upstream.sha256"
  fi
}

if [ "$MODE" = "--hashes" ]; then
  upstream_hashes
  exit 0
fi

groups="test_kube_exec test_kube_exec_auth test_service_account test_service_account_prune test_remove_addons test_await_node test_ocir test_upstream"
[ -n "$MODE" ] || groups="$groups test_module test_token_state test_root"

# Each group has its own simulated state, so they run in parallel.
pids=""
for group in $groups; do
  "$group" >"$WORK/$group.out" 2>&1 &
  pids="$pids $!"
done
# shellcheck disable=SC2086
wait $pids
for group in $groups; do cat "$WORK/$group.out"; done >"$WORK/all.out"
cat "$WORK/all.out"

failures=$(grep -c '^FAIL ' "$WORK/all.out")
echo "--- $(grep -Ec '^(ok  |FAIL) ' "$WORK/all.out") checks, $failures failures (bash ${BASH_VERSION})"
[ "$failures" -eq 0 ]
