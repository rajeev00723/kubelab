#!/usr/bin/env bash
# Stops and starts the whole lab in the right order.
#   ./lab.sh stop      shut the VMs down cleanly, then the worker and the master
#   ./lab.sh start     bring it all back: nodes, Vault, then the VMs one at a time
#   ./lab.sh status    memory of the Mac, nodes and VMs
# "stop" remembers in .lab-vms which VMs it switched off, and "start" switches those on again.
set -euo pipefail
cd "$(dirname "$0")"
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}
export KUBECONFIG="${KUBECONFIG/#\~/$HOME}"
LIST=.lab-vms
BOOT_WAIT=${BOOT_WAIT:-300}       # seconds a VM gets to boot before "start" goes on without it

die() { echo "$*" >&2; exit 1; }
wait_for() { # $1 seconds, then a command that must succeed
  local end=$((SECONDS + $1)); shift
  until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 3; done
}
up() { [ "$(limactl list --format '{{.Status}}' "$1" 2>/dev/null)" = Running ]; }
memory() {
  command -v top >/dev/null && top -l 1 2>/dev/null | grep PhysMem || true
  sysctl vm.swapusage 2>/dev/null || true
}
# Kubernetes keeps saying "Ready" for a while about a node that is gone. The boot ID tells the difference.
node_ready() {
  local id; id=$(limactl shell --workdir / "$1" cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r') || return 1
  [ -n "$id" ] && [ "$(kubectl get node "lima-$1" -o jsonpath='{.status.nodeInfo.bootID} {.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = "$id True" ]
}
gone() { ! kubectl -n "${1%/*}" get vmi "${1#*/}" >/dev/null 2>&1; }
# cloud-init writes a last line to the console at the end of every boot. Only look at lines from after we began.
booted() {
  kubectl -n "${1%/*}" logs -l "vmi.kubevirt.io/id=${1#*/}" --ignore-errors -c guest-console-log \
    --since="$((SECONDS + 1))s" --tail=-1 2>/dev/null | grep 'Cloud-init.*finished at' >/dev/null
}
wait_boot() {
  local t=$SECONDS
  if wait_for "$BOOT_WAIT" booted "$1"; then echo "   $1 booted, $((SECONDS - t)) s"
  else echo "   !! $1 has not finished booting after $BOOT_WAIT s. Watch it: virtctl -n ${1%/*} console ${1#*/}"; fi
}
switch_on() { virtctl -n "${1%/*}" start "${1#*/}" >/dev/null 2>&1 || [ "$(kubectl -n "${1%/*}" get vm "${1#*/}" -o jsonpath='{.spec.runStrategy}' 2>/dev/null)" = Always ]; }

case "${1:-}" in
stop)
  if up master && up worker; then
    # Not the namespace vms: Argo CD would switch those on again, and they hold no data
    VMS=$(kubectl get vm -A -o jsonpath='{range .items[?(@.spec.runStrategy=="Always")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' | grep -v '^vms/' || true)
    for vm in $VMS; do
      touch $LIST; grep -qx "$vm" $LIST || echo "$vm" >>$LIST
      echo "== shutting down $vm"
      virtctl -n "${vm%/*}" stop "${vm#*/}" >/dev/null
    done
    for vm in $VMS; do wait_for 240 gone "$vm" || echo "   !! $vm is still running, going on without waiting"; done
  fi
  # The worker first, so its pods can still sign off at the master
  for n in worker master; do if up $n; then echo "== stopping $n"; limactl stop $n; fi; done
  echo "The lab is stopped." ;;

start)
  echo "== the Mac's memory"; memory
  FRESH=
  for n in master worker; do if ! up $n; then echo "== starting $n"; limactl start --tty=false $n; [ $n = master ] || FRESH=1; fi; done
  echo "== waiting for the nodes"
  for n in master worker; do wait_for 300 node_ready $n || die "$n is not Ready. Look at: kubectl get nodes"; echo "   $n is Ready"; done
  echo "== waiting for KubeVirt"
  virt_api() { kubectl get --raw /apis/subresources.kubevirt.io/v1/version >/dev/null 2>&1; }
  wait_for 300 virt_api || die "KubeVirt does not answer. Look at: kubectl -n kubevirt get pods"
  if [ -s .vault-keys/init.json ]; then
    echo "== Vault"
    ./14-vault.sh unseal || ./14-vault.sh unseal || echo "   !! Vault stays sealed for now. Later: ./14-vault.sh unseal"
  fi
  echo "== VMs, one at a time (up to $((BOOT_WAIT / 60)) min each)"
  if [ -n "$FRESH" ]; then
    for vm in $(kubectl get vm -A -o jsonpath='{range .items[?(@.spec.runStrategy=="Always")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}'); do wait_boot "$vm"; done
  fi
  if [ -s $LIST ]; then
    # The database first
    for vm in $(grep '^demo/' $LIST || true) $(grep -v '^demo/' $LIST || true); do
      kubectl -n "${vm%/*}" get vm "${vm#*/}" >/dev/null 2>&1 || { echo "   $vm no longer exists, skipping"; continue; }
      if wait_for 120 switch_on "$vm"; then wait_boot "$vm"; else die "$vm could not be started. Run ./lab.sh start again."; fi
    done
    rm -f $LIST
  fi
  echo; ./lab.sh status ;;

status)
  echo "== the Mac's memory"; memory
  limactl list
  kubectl get nodes
  kubectl get vm -A ;;

*) sed -n '2,6p' "$0"; exit 1 ;;
esac
