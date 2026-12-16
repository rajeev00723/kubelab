#!/usr/bin/env bash
# Deletes both VMs and the kubeconfig. Irreversible.
limactl delete --force master worker
rm -f ~/.kube/config-kubevirt-lab
