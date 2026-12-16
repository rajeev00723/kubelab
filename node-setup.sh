#!/usr/bin/env bash
# Runs inside each VM as root: containerd + kubeadm/kubelet/kubectl.
set -euo pipefail
K8S_MINOR=${K8S_MINOR:-v1.36}

swapoff -a; sed -i '/\sswap\s/d' /etc/fstab

cat >/etc/modules-load.d/k8s.conf <<M
overlay
br_netfilter
M
modprobe overlay; modprobe br_netfilter
cat >/etc/sysctl.d/k8s.conf <<S
net.bridge.bridge-nf-call-iptables=1
net.bridge.bridge-nf-call-ip6tables=1
net.ipv4.ip_forward=1
S
sysctl --system >/dev/null

export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -yq containerd apt-transport-https ca-certificates curl gpg
mkdir -p /etc/containerd
containerd config default >/etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl restart containerd

mkdir -p /etc/apt/keyrings
curl -fsSL "https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/deb/Release.key" \
  | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_MINOR}/deb/ /" \
  >/etc/apt/sources.list.d/kubernetes.list
apt-get update -q
apt-get install -yq kubelet kubeadm kubectl
apt-mark hold kubelet kubeadm kubectl

# Pin the kubelet to the user-v2 address (192.168.104.x) that the nodes share.
NODE_IP=$(ip -4 -o addr show | awk '$4 ~ /^192\.168\.104\./ {split($4,a,"/"); print a[1]; exit}')
[ -n "$NODE_IP" ] || { echo "no 192.168.104.x address found" >&2; exit 1; }
echo "KUBELET_EXTRA_ARGS=--node-ip=${NODE_IP}" >/etc/default/kubelet
systemctl enable --now kubelet
echo "node ready for kubeadm, node IP ${NODE_IP}"
