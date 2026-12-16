#!/usr/bin/env bash
# Creates two Ubuntu 24.04 VMs (master, worker) with Lima on Apple Silicon.
# vz + nestedVirtualization gives /dev/kvm inside the VMs (needs M3+ and macOS 15+).
# Both VMs join Lima's user-v2 network, so they reach each other as lima-<name>.internal.
set -euo pipefail
cd "$(dirname "$0")"; source ./config.env

command -v limactl >/dev/null || brew install lima
command -v kubectl >/dev/null || brew install kubectl

create() {
  local name=$1 cpus=$2 mem=$3 fwd=$4
  if limactl list -q 2>/dev/null | grep -qx "$name"; then
    echo "VM $name already exists, skipping"; return
  fi
  limactl start --name="$name" --tty=false \
    --vm-type=vz --cpus="$cpus" --memory="$mem" --disk="$DISK" \
    --network=lima:user-v2 --mount-none \
    --set ".nestedVirtualization=true | .portForwards=$fwd" \
    template://ubuntu-24.04
}

# master: forward only the API server (6443) to the Mac, ignore everything else
create master "$MASTER_CPUS" "$MASTER_MEMORY" \
  '[{"guestPort":6443,"hostPort":6443},{"guestPortRange":[1,65535],"ignore":true}]'
# worker: forward nothing (avoids port clashes with master)
create worker "$WORKER_CPUS" "$WORKER_MEMORY" \
  '[{"guestPortRange":[1,65535],"ignore":true}]'

for vm in master worker; do
  echo "== $vm"
  limactl shell "$vm" -- bash -c 'ls -l /dev/kvm && ip -4 -o addr | grep 192.168.104'
done
