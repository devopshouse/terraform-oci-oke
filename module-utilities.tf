# Copyright (c) 2017, 2023 Oracle Corporation and/or its affiliates.
# Licensed under the Universal Permissive License v 1.0 as shown at https://oss.oracle.com/licenses/upl

module "utilities" {
  count  = local.cluster_enabled && local.operator_enabled ? 1 : 0
  source = "./modules/utilities"
  region = var.region

  # Cluster
  await_node_readiness = var.await_node_readiness
  expected_node_count  = local.worker_count_expected
  worker_pools         = one(module.workers[*].worker_pools)

  # Local execution
  cluster_id              = local.cluster_id
  kube_exec_local         = local.kube_exec_local
  kube_exec_script        = local.kube_exec_script
  kube_exec_kube_endpoint = local.kube_exec_kube_endpoint
  kube_exec_oci_profile   = local.kube_exec_oci_profile
  kube_exec_server        = local.kube_exec_server
  kube_exec_ca            = local.kube_exec_ca
  kube_exec_token         = length(module.extensions) > 0 ? module.extensions[0].kube_exec_token : ""

  # Bastion/operator connection
  ssh_private_key = sensitive(local.ssh_private_key)
  bastion_host    = local.bastion_public_ip
  bastion_user    = var.bastion_user
  operator_host   = local.operator_private_ip
  operator_user   = var.operator_user

  # OCIR
  ocir_email_address    = var.ocir_email_address
  ocir_secret_id        = var.ocir_secret_id
  ocir_secret_name      = var.ocir_secret_name
  ocir_secret_namespace = var.ocir_secret_namespace
  ocir_username         = var.ocir_username

  # Worker pool draining
  expected_drain_count           = local.worker_drain_expected
  worker_drain_delete_local_data = var.worker_drain_delete_local_data
  worker_drain_ignore_daemonsets = var.worker_drain_ignore_daemonsets
  worker_drain_timeout_seconds   = var.worker_drain_timeout_seconds
}
