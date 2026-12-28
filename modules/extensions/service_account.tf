# Copyright (c) 2024 Oracle Corporation and/or its affiliates.
# Licensed under the Universal Permissive License v 1.0 as shown at https://oss.oracle.com/licenses/upl

locals {
  sa_with_cluster_role_bindings = {
    for k, v in var.service_accounts : k => v
    if lookup(v, "sa_cluster_role_binding", null) != null
  }
  sa_with_role_bindings = {
    for k, v in var.service_accounts : k => v
    if lookup(v, "sa_role_binding", null) != null
  }

  service_account_rbac_template = "${path.module}/templates/service-account-rbac.sh.tpl"
  service_account_rbac_vars = {
    for k, v in merge(local.sa_with_cluster_role_bindings, local.sa_with_role_bindings) : k => {
      sa_name              = v.sa_name
      sa_namespace         = v.sa_namespace
      cluster_role         = lookup(v, "sa_cluster_role", "")
      cluster_role_binding = coalesce(lookup(v, "sa_cluster_role_binding", null), "none")
      role                 = lookup(v, "sa_role", "")
      role_binding         = coalesce(lookup(v, "sa_role_binding", null), "none")
    }
  }

  service_account_objects = sort(distinct(flatten([
    for k, v in local.service_account_rbac_vars : concat(
      ["serviceaccount/${v.sa_namespace}/${v.sa_name}"],
      v.cluster_role_binding != "none" ? ["clusterrolebinding//${v.cluster_role_binding}"] : [],
      v.role_binding != "none" ? ["rolebinding/${v.sa_namespace}/${v.role_binding}"] : [],
    )
  ])))
  service_account_prune_script = templatefile("${path.module}/templates/service-account-prune.sh.tpl", {
    label_key = "terraform-oci-oke/state-id"
    state_id  = var.state_id
    desired   = join("\n", local.service_account_objects)
  })
}

resource "null_resource" "service_account_crb" {
  for_each = var.create_service_account && !var.kube_exec_local ? local.sa_with_cluster_role_bindings : {}

  triggers = {
    service_account_name                 = each.value.sa_name
    service_account_namespace            = each.value.sa_namespace
    service_account_cluster_role         = each.value.sa_cluster_role
    service_account_cluster_role_binding = each.value.sa_cluster_role_binding
    cluster_private_endpoint             = var.cluster_private_endpoint

    # Parameters ignored as triggers in the life_cycle block. Required to establish connections.
    bastion_host        = var.use_bastion ? var.bastion_host : null
    bastion_user        = var.use_bastion ? var.bastion_user : null
    bastion_private_key = var.use_bastion ? var.ssh_private_key : null
    ssh_private_key     = var.ssh_private_key
    operator_host       = var.operator_host
    operator_user       = var.operator_user
  }

  connection {
    bastion_host        = self.triggers.bastion_host
    bastion_user        = self.triggers.bastion_user
    bastion_private_key = self.triggers.bastion_private_key
    host                = self.triggers.operator_host
    user                = self.triggers.operator_user
    private_key         = self.triggers.ssh_private_key
    timeout             = "10m"
    type                = "ssh"
  }

  provisioner "remote-exec" {
    inline = [templatefile(local.service_account_rbac_template, merge(
      local.service_account_rbac_vars[each.key], { role_binding = "none" }
    ))]
  }

  lifecycle {
    ignore_changes = [
      triggers["bastion_host"],
      triggers["bastion_user"],
      triggers["ssh_private_key"],
      triggers["operator_host"],
      triggers["operator_user"]
    ]
  }
}

resource "null_resource" "service_account_rb" {
  for_each = var.create_service_account && !var.kube_exec_local ? local.sa_with_role_bindings : {}

  triggers = {
    service_account_name         = each.value.sa_name
    service_account_namespace    = each.value.sa_namespace
    service_account_cluster_role = each.value.sa_cluster_role
    service_account_role         = lookup(each.value, "sa_role", "")
    service_account_role_binding = each.value.sa_role_binding
    cluster_private_endpoint     = var.cluster_private_endpoint

    # Parameters ignored as triggers in the life_cycle block. Required to establish connections.
    bastion_host    = var.bastion_host
    bastion_user    = var.bastion_user
    ssh_private_key = var.ssh_private_key
    operator_host   = var.operator_host
    operator_user   = var.operator_user
  }

  connection {
    bastion_host        = self.triggers.bastion_host
    bastion_user        = self.triggers.bastion_user
    bastion_private_key = self.triggers.ssh_private_key
    host                = self.triggers.operator_host
    user                = self.triggers.operator_user
    private_key         = self.triggers.ssh_private_key
    timeout             = "10m"
    type                = "ssh"
  }

  provisioner "remote-exec" {
    inline = [templatefile(local.service_account_rbac_template, merge(
      local.service_account_rbac_vars[each.key], { cluster_role_binding = "none" }
    ))]
  }

  lifecycle {
    ignore_changes = [
      triggers["bastion_host"],
      triggers["bastion_user"],
      triggers["ssh_private_key"],
      triggers["operator_host"],
      triggers["operator_user"]
    ]
  }
}

# Deletes from the cluster what leaves service_accounts. Not a destroy provisioner: it would also run when switching
# between the SSH and local modes and when the resources are replaced.
resource "null_resource" "service_account_prune" {
  count = var.create_service_account && !var.kube_exec_local ? 1 : 0

  triggers = {
    cluster_id = var.cluster_id
    objects    = join(",", local.service_account_objects)
  }

  connection {
    bastion_host        = var.use_bastion ? var.bastion_host : null
    bastion_user        = var.use_bastion ? var.bastion_user : null
    bastion_private_key = var.use_bastion ? var.ssh_private_key : null
    host                = var.operator_host
    user                = var.operator_user
    private_key         = var.ssh_private_key
    timeout             = "10m"
    type                = "ssh"
  }

  provisioner "remote-exec" {
    inline = [local.service_account_prune_script]
  }

  depends_on = [
    null_resource.service_account_crb,
    null_resource.service_account_rb,
  ]
}

# Resource to get service account token for cluster role bindings
resource "null_resource" "service_account_token_crb" {
  for_each = var.create_service_account && !var.kube_exec_local ? local.sa_with_cluster_role_bindings : {}

  triggers = {
    service_account_name      = each.value.sa_name
    service_account_namespace = each.value.sa_namespace
    # Re-run when the service account is created/updated
    service_account_id = null_resource.service_account_crb[each.key].id
    # Force update when code changes - using secret-based token method (permanent token)
    token_method = "secret_based_token_v1"

    # Connection parameters stored in triggers so destroy provisioner can reference via self
    bastion_host        = var.use_bastion ? var.bastion_host : null
    bastion_user        = var.use_bastion ? var.bastion_user : null
    bastion_private_key = var.use_bastion ? var.ssh_private_key : null
    ssh_private_key     = var.ssh_private_key
    operator_host       = var.operator_host
    operator_user       = var.operator_user
  }

  connection {
    bastion_host        = self.triggers.bastion_host
    bastion_user        = self.triggers.bastion_user
    bastion_private_key = self.triggers.bastion_private_key
    host                = self.triggers.operator_host
    user                = self.triggers.operator_user
    private_key         = self.triggers.ssh_private_key
    timeout             = "10m"
    type                = "ssh"
  }

  provisioner "remote-exec" {
    inline = [
      "sleep 5", # Wait for service account to be ready
      "SECRET_NAME=\"${self.triggers.service_account_name}-token-secret\"",
      "# Create secret of type service-account-token if it doesn't exist",
      "if ! kubectl get secret -n ${self.triggers.service_account_namespace} $SECRET_NAME >/dev/null 2>&1; then",
      "  cat <<EOF | kubectl apply --validate=false -f -",
      "apiVersion: v1",
      "kind: Secret",
      "metadata:",
      "  name: $SECRET_NAME",
      "  namespace: ${self.triggers.service_account_namespace}",
      "  annotations:",
      "    kubernetes.io/service-account.name: ${self.triggers.service_account_name}",
      "type: kubernetes.io/service-account-token",
      "EOF",
      "fi",
      "# Wait for Kubernetes to populate the token",
      "sleep 10",
      "TOKEN=$(kubectl get secret -n ${self.triggers.service_account_namespace} $SECRET_NAME -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || echo '')",
      "if [ -z \"$TOKEN\" ]; then",
      "  echo 'Waiting for service account token to be populated...' >&2",
      "  sleep 15",
      "  TOKEN=$(kubectl get secret -n ${self.triggers.service_account_namespace} $SECRET_NAME -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || echo '')",
      "fi"
    ]
  }

  depends_on = [
    null_resource.service_account_crb
  ]

  lifecycle {
    ignore_changes = [
      triggers["token_method"],
      triggers["bastion_host"],
      triggers["bastion_user"],
      triggers["bastion_private_key"],
      triggers["ssh_private_key"],
      triggers["operator_host"],
      triggers["operator_user"]
    ]
  }
}

# Resource to get service account token for role bindings
resource "null_resource" "service_account_token_rb" {
  for_each = var.create_service_account && !var.kube_exec_local ? local.sa_with_role_bindings : {}

  triggers = {
    service_account_name      = each.value.sa_name
    service_account_namespace = each.value.sa_namespace
    # Re-run when the service account is created/updated
    service_account_id = null_resource.service_account_rb[each.key].id
    # Force update when code changes - using secret-based token method (permanent token)
    token_method = "secret_based_token_v1"

    # Parameters ignored as triggers in the life_cycle block. Required to establish connections.
    bastion_host        = var.use_bastion ? var.bastion_host : null
    bastion_user        = var.use_bastion ? var.bastion_user : null
    bastion_private_key = var.use_bastion ? var.ssh_private_key : null
    ssh_private_key     = var.ssh_private_key
    operator_host       = var.operator_host
    operator_user       = var.operator_user
  }

  connection {
    bastion_host        = self.triggers.bastion_host
    bastion_user        = self.triggers.bastion_user
    bastion_private_key = self.triggers.bastion_private_key
    host                = self.triggers.operator_host
    user                = self.triggers.operator_user
    private_key         = self.triggers.ssh_private_key
    timeout             = "10m"
    type                = "ssh"
  }

  provisioner "remote-exec" {
    inline = [
      "sleep 5", # Wait for service account to be ready
      "SECRET_NAME=\"${self.triggers.service_account_name}-token-secret\"",
      "# Create secret of type service-account-token if it doesn't exist",
      "if ! kubectl get secret -n ${self.triggers.service_account_namespace} $SECRET_NAME >/dev/null 2>&1; then",
      "  cat <<EOF | kubectl apply --validate=false -f -",
      "apiVersion: v1",
      "kind: Secret",
      "metadata:",
      "  name: $SECRET_NAME",
      "  namespace: ${self.triggers.service_account_namespace}",
      "  annotations:",
      "    kubernetes.io/service-account.name: ${self.triggers.service_account_name}",
      "type: kubernetes.io/service-account-token",
      "EOF",
      "fi",
      "# Wait for Kubernetes to populate the token",
      "sleep 10",
      "TOKEN=$(kubectl get secret -n ${self.triggers.service_account_namespace} $SECRET_NAME -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || echo '')",
      "if [ -z \"$TOKEN\" ]; then",
      "  echo 'Waiting for service account token to be populated...' >&2",
      "  sleep 15",
      "  TOKEN=$(kubectl get secret -n ${self.triggers.service_account_namespace} $SECRET_NAME -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null || echo '')",
      "fi"
    ]
  }

  depends_on = [
    null_resource.service_account_rb
  ]

  lifecycle {
    ignore_changes = [
      triggers["token_method"],
      triggers["bastion_host"],
      triggers["bastion_user"],
      triggers["bastion_private_key"],
      triggers["ssh_private_key"],
      triggers["operator_host"],
      triggers["operator_user"]
    ]
  }
}