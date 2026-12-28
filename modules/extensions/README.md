# Extensions

This sub-module deploys Kubernetes extensions via Helm charts or YAML manifests, including Cilium, Multus, Prometheus, Gatekeeper, ArgoCD, and more.

## Usage

Refer to the [Extensions section](../../docs/terraformoptions.md#extensions) of the module documentation.

## Where the commands run

The commands of the extensions run over SSH on the operator, or on the machine running Terraform when `create_operator = false` and `operator_private_ip` is not set. See [Running without an operator](../../docs/terraformoptions.md#running-without-an-operator).

In the second case, `kube_exec_local.tf` repeats the commands of the SSH resources. `tests/kube_exec/run.sh` fails when one of these resources changes, naming the file to review.
