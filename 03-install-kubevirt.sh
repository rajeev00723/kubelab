#!/usr/bin/env bash
# Installs the latest stable KubeVirt + virtctl and boots a small test VM.
set -euo pipefail
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}

KV=$(curl -fsSL https://storage.googleapis.com/kubevirt-prow/release/kubevirt/kubevirt/stable.txt)
echo "== KubeVirt $KV"
kubectl apply --server-side --force-conflicts -f "https://github.com/kubevirt/kubevirt/releases/download/${KV}/kubevirt-operator.yaml"
kubectl wait crd kubevirts.kubevirt.io --for=condition=Established --timeout=120s
kubectl apply -f "https://github.com/kubevirt/kubevirt/releases/download/${KV}/kubevirt-cr.yaml"
kubectl -n kubevirt wait kv kubevirt --for=condition=Available --timeout=15m

if ! command -v virtctl >/dev/null; then
  echo "== installing virtctl to /usr/local/bin (may ask for sudo)"
  curl -fsSL -o /tmp/virtctl "https://github.com/kubevirt/kubevirt/releases/download/${KV}/virtctl-${KV}-darwin-arm64"
  chmod +x /tmp/virtctl && sudo mv /tmp/virtctl /usr/local/bin/virtctl
fi

echo "== test VM (Ubuntu 24.04 arm64, EFI-bootable)"
kubectl apply -f testvm.yaml
kubectl wait vmi/testvm --for=create --timeout=2m
kubectl wait vmi/testvm --for=condition=Ready --timeout=10m
kubectl get vmi -o wide
echo; echo "Console: virtctl console testvm   (login ubuntu / ubuntu, exit with Ctrl+])"
