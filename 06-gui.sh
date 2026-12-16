#!/usr/bin/env bash
# GUIs for the lab:
#   ./06-gui.sh install   install Headlamp and k9s, and check Hubble UI
# (KubeVirt Manager was dropped: its image is amd64-only and fails on Apple Silicon)
#   ./06-gui.sh open      start all browser UIs (Ctrl+C stops them)
set -euo pipefail
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}
export HOMEBREW_NO_AUTO_UPDATE=1

install() {
  echo "== Mac apps: Headlamp (desktop) and k9s (terminal)"
  [ -d /Applications/Headlamp.app ] || brew install --cask headlamp
  command -v k9s >/dev/null || brew install k9s

  echo "== Hubble UI"
  if ! kubectl -n kube-system rollout status deploy/hubble-ui --timeout=3m; then
    echo "!! hubble-ui still not ready. Scheduling events:"
    kubectl -n kube-system describe pod -l k8s-app=hubble-ui | sed -n '/Events:/,$p'
    echo "!! Node capacity vs requests:"
    kubectl describe node lima-worker | sed -n '/Allocated resources:/,/Events:/p'
  fi
  kubectl -n kube-system rollout status deploy/hubble-relay --timeout=2m || true
}

open_uis() {
  echo "== starting port-forwards (Ctrl+C to stop all)"
  pids=()
  kubectl -n kube-system port-forward svc/hubble-ui 12000:80 >/dev/null & pids+=($!)
  kubectl -n demo port-forward svc/web 8080:8080 >/dev/null 2>&1 & pids+=($!)
  trap 'kill ${pids[*]} 2>/dev/null' EXIT
  sleep 3
  cat <<MSG

  Hubble UI (traffic map)    http://localhost:12000   pick namespace "demo"
  Adminer (demo DB web UI)   http://localhost:8080    server db, user app, password apppass
  Headlamp (desktop app)     open -a Headlamp, then load ~/.kube/config-kubevirt-lab
                             VMs: Custom Resources > kubevirt.io > VirtualMachines
  k9s (terminal)             k9s --kubeconfig ~/.kube/config-kubevirt-lab   then :vmi
  VM screen (VNC)            virtctl -n demo vnc dbvm --proxy-only --port 5901
                             then Finder > Go > Connect to Server > vnc://localhost:5901
MSG
  command -v open >/dev/null && { open http://localhost:12000; }
  wait
}

case "${1:-install}" in
  install) install; echo; echo "Done. Now run: ./06-gui.sh open" ;;
  open) open_uis ;;
  *) echo "usage: $0 [install|open]"; exit 1 ;;
esac
