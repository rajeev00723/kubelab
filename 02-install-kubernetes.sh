#!/usr/bin/env bash
# Installs Kubernetes on both VMs, inits the master, joins the worker,
# installs the CNI (Cilium by default, or Flannel), and copies the kubeconfig to the Mac.
set -euo pipefail
cd "$(dirname "$0")"; source ./config.env
CNI=${CNI:-cilium}

for vm in master worker; do
  echo "== preparing $vm"
  limactl shell "$vm" -- sudo K8S_MINOR="$K8S_MINOR" bash -s < node-setup.sh
done

MASTER_IP=$(limactl shell master -- ip -4 -o addr show | awk '$4 ~ /^192\.168\.104\./ {split($4,a,"/"); print a[1]; exit}')
SKIP=""
# Cilium replaces kube-proxy, so don't install it
[ "$CNI" = cilium ] && SKIP="--skip-phases=addon/kube-proxy"
echo "== kubeadm init on master ($MASTER_IP), CNI=$CNI"
limactl shell master -- sudo kubeadm init $SKIP \
  --apiserver-advertise-address="$MASTER_IP" \
  --apiserver-cert-extra-sans=127.0.0.1,lima-master.internal \
  --pod-network-cidr="$POD_CIDR"

echo "== joining worker"
JOIN=$(limactl shell master -- sudo kubeadm token create --print-join-command)
limactl shell worker -- sudo $JOIN

echo "== kubeconfig -> ~/.kube/config-kubevirt-lab"
mkdir -p ~/.kube
limactl shell master -- sudo cat /etc/kubernetes/admin.conf \
  | sed "s#server: https://.*:6443#server: https://127.0.0.1:6443#" > ~/.kube/config-kubevirt-lab
export KUBECONFIG=~/.kube/config-kubevirt-lab

if [ "$CNI" = cilium ]; then
  command -v cilium >/dev/null || brew install cilium-cli
  echo "== Cilium ${CILIUM_VERSION} (kube-proxy replacement)"
  # socketLB.hostNamespaceOnly=true is required for KubeVirt VMs to reach Services
  cilium install --version "${CILIUM_VERSION#v}" \
    --set kubeProxyReplacement=true \
    --set k8sServiceHost="$MASTER_IP" \
    --set k8sServicePort=6443 \
    --set ipam.mode=kubernetes \
    --set socketLB.hostNamespaceOnly=true
  cilium status --wait --wait-duration 10m
else
  echo "== Flannel (bound to the user-v2 NIC)"
  curl -fsSL https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml \
    | awk '{print} /- --kube-subnet-mgr/ {print "        - --iface-regex=^192\\.168\\.104\\."}' \
    | kubectl apply -f -
fi

kubectl wait --for=condition=Ready node --all --timeout=300s
kubectl get nodes -o wide
echo; echo "Run: export KUBECONFIG=~/.kube/config-kubevirt-lab"
