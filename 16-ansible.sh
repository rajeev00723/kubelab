#!/usr/bin/env bash
# Module 16: Ansible. Creates two VMs and sets up what is inside them, the same way every time.
#   ./16-ansible.sh install         Ansible and an SSH key, both in .ansible/ in this folder
#   ./16-ansible.sh vms             create web1 and web2 in the namespace "fleet"
#   ./16-ansible.sh setup [args]    set up the guests. Extra words go to ansible-playbook: --check --diff
#   ./16-ansible.sh test            nothing to do on a second run, damage is repaired
#   ./16-ansible.sh open            both web pages in the browser (Ctrl+C stops)
#   ./16-ansible.sh ssh web1        log in, the way Ansible does
#   ./16-ansible.sh status          what Ansible finds, and what KubeVirt knows about the guests
#   ./16-ansible.sh uninstall       remove the VMs and .ansible/
set -euo pipefail
cd "$(dirname "$0")"
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}
export KUBECONFIG="${KUBECONFIG/#\~/$HOME}"
export HOMEBREW_NO_AUTO_UPDATE=1
export ANSIBLE_CONFIG="$PWD/ansible/ansible.cfg"
export OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES      # macOS stops Ansible's worker processes without this
NS=fleet
KEY=.ansible/id_ed25519
BIN=$PWD/.ansible/venv/bin
PORT=${PORT:-8101}

die() { echo "$*" >&2; exit 1; }
wait_for() { # $1 seconds, then a command that must succeed
  local end=$((SECONDS + $1)); shift
  until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 3; done
}
need_install() {
  [ -x "$BIN/ansible-playbook" ] && [ -f "$KEY" ] || die "Run ./16-ansible.sh install first."
  command -v virtctl >/dev/null || die "virtctl is missing. ./03-install-kubevirt.sh installs it."
}
need_vms() {
  need_install
  [ -n "$(vms)" ] || die "There are no VMs for Ansible yet. Run ./16-ansible.sh vms first."
}
vms() { kubectl -n $NS get vm -l setup=ansible -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null; }
play() { local book=$1; shift; "$BIN/ansible-playbook" "ansible/$book" "$@"; }
in_vm() { # $1 = VM, then a command. Without one you get a shell
  local vm=$1; shift
  ssh -i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o ProxyCommand="virtctl port-forward --stdio=true vm/$vm/$NS 22" "ubuntu@$vm" "$@"
}
title() { in_vm "$1" curl -s localhost | sed -n 's/.*<h1>\(.*\)<.h1>.*/\1/p'; }
# macOS moves the memory of the Lima VMs to disk when it runs short. Inside them nothing shows it,
# except that VMs hardly get anywhere.
check_swap() {
  local mb; mb=$(sysctl -n vm.swapusage 2>/dev/null | sed -n 's/.*used = \([0-9]*\).*/\1/p')
  [ "${mb:-0}" -lt 4000 ] || echo "!! This Mac has $mb MB in swap, so new VMs may take very long to boot. See the gotchas in lessons/16-ansible.md"
}
# Ansible hides why a tunnel closes. This shows it, and how far the VM got with booting
why_no_ssh() {
  local vm out down=
  for vm in $(vms); do
    out=$(in_vm "$vm" true 2>&1 </dev/null) && continue
    down=1; echo "!! No SSH to $vm: $(echo "$out" | grep -v '^$' | head -1)"
    echo "   the last lines on its console:"
    kubectl -n $NS logs -l "vmi.kubevirt.io/id=$vm" -c guest-console-log --tail=6 2>/dev/null | sed 's/^/      /'
  done
  [ -n "$down" ] || echo "All VMs answer now. If one was only slow to boot, run ./16-ansible.sh setup again."
  check_swap
}
# Asks the Service from a pod, so a random web VM answers
page() { kubectl -n demo exec web-client -- wget -qO- -T 4 http://web.$NS/ 2>/dev/null || true; }

case "${1:-}" in
install)
  command -v virtctl >/dev/null || die "virtctl is missing. ./03-install-kubevirt.sh installs it."
  command -v uv >/dev/null || brew install uv
  echo "== Ansible, with its own Python, in .ansible/venv (about 400 MB)"
  # Separate from conda and Homebrew's Python, so neither can break the other
  [ -x "$BIN/python" ] || uv venv --quiet --managed-python --python 3.13 .ansible/venv
  uv pip install --quiet --python "$BIN/python" -r ansible/requirements.txt
  "$BIN/ansible" --version | head -1
  "$BIN/ansible-galaxy" collection list 2>/dev/null | grep -E '^(kubevirt|kubernetes)\.core ' | sort -u | sed 's/^/   /'
  [ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -C kubelab-ansible -f "$KEY"
  echo "== SSH key: $KEY (stays on this Mac, not in Git)"
  echo; echo "Next: ./16-ansible.sh vms" ;;

vms)
  need_install; check_swap
  echo "== creating the VMs from ansible/vms.yml (1-3 min the first time)"
  if ! play vms.yml; then
    echo "!! Not finished. What Kubernetes says:"
    kubectl -n $NS get vm,pods -o wide || true
    kubectl -n $NS get events --field-selector type=Warning --sort-by=.lastTimestamp | tail -8
    exit 1
  fi
  kubectl -n $NS get vmi
  echo; echo "They run, but nothing is set up inside yet. Next: ./16-ansible.sh setup" ;;

setup)
  need_vms; shift
  play site.yml "$@" || { why_no_ssh; exit 1; }
  echo; echo "Next: ./16-ansible.sh test" ;;

test)
  need_vms
  FAIL=0
  ok()  { echo "   -> PASS: $1"; }
  bad() { echo "   -> FAIL: $1"; FAIL=1; }
  # Runs site.yml and keeps the output. changed() then reads a VM's line in the summary at the end
  OUT=
  run() { if OUT=$(ANSIBLE_NOCOLOR=1 play site.yml "$@" 2>&1); then return 0; else echo "$OUT" | tail -25 | sed 's/^/      /'; return 1; fi; }
  changed() { echo "$OUT" | sed -n "s/^$1 .* changed=\([0-9]*\) .*/\1/p"; }
  VMS=$(vms); FIRST=$(echo "$VMS" | head -1)

  echo "== 1) Ansible gets into every VM, through the Kubernetes API"
  for vm in $VMS; do
    if "$BIN/ansible" "$vm" -m ping >/dev/null 2>&1; then ok "$vm answers"; else "$BIN/ansible" "$vm" -m ping || true; bad "no answer from $vm"; fi
  done

  echo "== 2) every VM serves its page, behind one Service"
  if ! kubectl -n demo get pod web-client >/dev/null 2>&1; then bad "there is no pod demo/web-client to ask from. Run: kubectl apply -f demo/20-apps.yaml"
  else
    for vm in $VMS; do
      answers() { case $(page) in *"This is $vm,"*) return 0 ;; *) return 1 ;; esac; }
      if wait_for 90 answers; then ok "$vm: $(title "$vm")"; else bad "never got the page of $vm. Did ./16-ansible.sh setup finish?"; fi
    done
  fi

  echo "== 3) KubeVirt can look inside, thanks to the guest agent"
  for vm in $VMS; do
    os() { [ -n "$(kubectl -n $NS get vmi "$vm" -o jsonpath='{.status.guestOSInfo.prettyName}')" ]; }
    if wait_for 60 os; then ok "$vm runs $(kubectl -n $NS get vmi "$vm" -o jsonpath='{.status.guestOSInfo.prettyName}')"; else bad "KubeVirt knows nothing about the system in $vm"; fi
  done

  echo "== 4) a second run has nothing to do"
  if run; then
    for vm in $VMS; do
      if [ "$(changed "$vm")" = 0 ]; then ok "$vm: 0 changes"; else echo "$OUT" | grep -B3 '^changed: ' | sed 's/^/      /' || true; bad "$vm: $(changed "$vm") changes"; fi
    done
  else bad "the playbook failed"; fi

  echo "== 5) break $FIRST by hand: other page, nginx stopped"
  in_vm "$FIRST" 'echo hacked | sudo tee /var/www/html/index.html >/dev/null; sudo systemctl stop nginx'
  if run --check; then
    if [ "$(changed "$FIRST")" = 2 ]; then ok "a dry run (--check) finds both changes"; else bad "the dry run found $(changed "$FIRST") changes, not 2"; fi
  else bad "the dry run failed"; fi
  if [ "$(in_vm "$FIRST" systemctl is-active nginx || true)" = inactive ]; then ok "and it changed nothing"; else bad "nginx runs again after a dry run"; fi
  if run; then
    for vm in $VMS; do
      WANT=0; [ "$vm" != "$FIRST" ] || WANT=2
      if [ "$(changed "$vm")" = $WANT ]; then ok "real run: $WANT changes on $vm"; else bad "real run: $(changed "$vm") changes on $vm, not $WANT"; fi
    done
  else bad "the repair failed"; fi
  case $(in_vm "$FIRST" curl -s localhost) in *"This is $FIRST,"*) ok "$FIRST serves its page again" ;; *) bad "$FIRST is still broken" ;; esac
  exit $FAIL ;;

open)
  need_vms
  pids=(); trap 'kill ${pids[*]} 2>/dev/null' EXIT
  P=$PORT; URLS=()
  for vm in $(vms); do
    virtctl -n $NS port-forward "vm/$vm" "$P:80" >/dev/null 2>&1 & pids+=($!)
    echo "  $vm   http://localhost:$P"; URLS+=("http://localhost:$P"); P=$((P + 1))
  done
  sleep 3
  echo; echo "Ctrl+C stops them."
  command -v open >/dev/null && open "${URLS[@]}"
  wait ;;

ssh)
  need_vms
  [ -n "${2:-}" ] || die "Which VM? $(vms | tr '\n' ' ')"
  shift; in_vm "$@" ;;

status)
  need_vms
  echo "== what Ansible finds"; "$BIN/ansible-inventory" --graph
  echo "== what KubeVirt knows about the guests"
  kubectl -n $NS get vmi -o custom-columns='VM:.metadata.name,PHASE:.status.phase,NODE:.status.nodeName,IP:.status.interfaces[0].ipAddress,SYSTEM:.status.guestOSInfo.prettyName,KERNEL:.status.guestOSInfo.kernelRelease' ;;

uninstall)
  echo "== the VMs and everything else in $NS"
  kubectl delete ns $NS --ignore-not-found
  echo "== Ansible and the SSH key"
  rm -rf .ansible ;;

*) sed -n '2,10p' "$0"; exit 1 ;;
esac
