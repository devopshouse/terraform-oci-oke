# Selection between SSH and local execution in the root module, with a mocked OCI provider.

mock_provider "oci" {
  mock_data "oci_containerengine_cluster_kube_config" {
    defaults = {
      content = "clusters:\n- name: c\n  cluster:\n    server: https://10.0.0.1:6443\n    certificate-authority-data: c3ludGhldGljLWNh\n"
    }
  }
  mock_data "oci_core_services" {
    defaults = {
      services = [{ cidr_block = "all-gru-services", description = "All", id = "ocid1.service", name = "All GRU Services" }]
    }
  }
  mock_data "oci_identity_availability_domains" {
    defaults = {
      availability_domains = [{ compartment_id = "ocid1.tenancy", id = "ocid1.ad", name = "test:SA-SAOPAULO-1-AD-1" }]
    }
  }
}

mock_provider "oci" {
  alias = "home"
}

variables {
  tenancy_id             = "ocid1.tenancy"
  compartment_id         = "ocid1.compartment"
  region                 = "sa-saopaulo-1"
  create_cluster         = true
  cluster_type           = "enhanced"
  create_bastion         = false
  create_iam_resources   = true
  ssh_private_key        = "synthetic"
  ssh_public_key         = "synthetic"
  create_service_account = true
  metrics_server_install = false
  worker_pools           = {}
  operator_image_type    = "custom"
  operator_image_id      = "ocid1.image"
}

run "with_operator" {
  command = plan

  variables {
    create_operator = true
  }

  assert {
    condition     = !local.kube_exec_local && local.create_iam_operator_policy && length(module.operator) == 1
    error_message = "create_operator = true must keep SSH and the operator resources."
  }
}

run "with_existing_operator" {
  command = plan

  variables {
    create_operator     = false
    operator_private_ip = "10.0.0.9"
  }

  assert {
    condition     = !local.kube_exec_local && local.create_iam_operator_policy && length(module.extensions) == 1
    error_message = "operator_private_ip must keep SSH."
  }
}

run "without_operator" {
  command = plan

  variables {
    create_operator     = false
    config_file_profile = "custom"
  }

  assert {
    condition     = local.kube_exec_local && !local.create_iam_operator_policy
    error_message = "Without an operator the commands must run locally, with no operator IAM policy."
  }

  assert {
    condition     = length(module.operator) == 0 && length(module.extensions) == 1 && length(module.utilities) == 1
    error_message = "Extensions and utilities must stay enabled without an operator."
  }

  assert {
    condition     = module.network.operator_nsg_id == null
    error_message = "Local mode must not create the operator NSG."
  }

  assert {
    condition     = local.kube_exec_oci_profile == "custom"
    error_message = "config_file_profile must reach the local commands."
  }
}

run "default_profile_is_not_passed" {
  command = plan

  variables {
    create_operator = false
  }

  assert {
    condition     = local.kube_exec_oci_profile == ""
    error_message = "The default profile must leave the resolution to the OCI CLI."
  }
}
