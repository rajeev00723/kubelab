#!/usr/bin/env bash
# Module 15: Kyverno. Rules for what a VM must look like, checked before it is created.
#   ./15-kyverno.sh install    Kyverno and the policies. They only warn at first
#   ./15-kyverno.sh report     what runs today and breaks a rule
#   ./15-kyverno.sh enforce    refuse VMs that break a rule (running VMs are left alone)
#   ./15-kyverno.sh test       ask the API server about good and bad VMs, without creating any
#   ./15-kyverno.sh warn       back to warnings only
#   ./15-kyverno.sh ui         the policies and reports in the browser (Ctrl+C stops). Changes no policy
#   ./15-kyverno.sh ui-off     remove that web page again, to free its memory
#   ./15-kyverno.sh status     pods, policies, exceptions
#   ./15-kyverno.sh uninstall  remove the policies, the reports and Kyverno
set -euo pipefail
cd "$(dirname "$0")"
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}
export HOMEBREW_NO_AUTO_UPDATE=1
NS=kyverno
CHART_VERSION=3.10.0        # Kyverno 1.20.0
CHART_REPO=${CHART_REPO:-https://kyverno.github.io/kyverno/}
UI_CHART_VERSION=3.11.2     # Policy Reporter
UI_CHART_REPO=${UI_CHART_REPO:-https://kyverno.github.io/policy-reporter}
UI_PORT=${UI_PORT:-8099}
VM_POLICIES="vm-size vm-app-label"      # these can refuse. image-tag only reports

die() { echo "$*" >&2; exit 1; }
wait_for() { # $1 seconds, then a command that must succeed
  local end=$((SECONDS + $1)); shift
  until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 2; done
}
set_action() { # Deny or Warn
  kubectl get validatingpolicy $VM_POLICIES >/dev/null 2>&1 || die "The policies are not there. Run ./15-kyverno.sh install first."
  local p
  for p in $VM_POLICIES; do
    kubectl patch validatingpolicy "$p" --type merge -p "{\"spec\":{\"validationActions\":[\"$1\",\"Audit\"]}}" >/dev/null
  done
}
action() { kubectl get validatingpolicy "$1" -o jsonpath='{.spec.validationActions[0]}'; }

# Prints a small VM. $1 name, $2 the cpu line, $3 memory, $4 labels
vm_yaml() { cat <<YAML
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata: {name: $1, namespace: demo}
spec:
  runStrategy: Halted
  template:
    metadata: {labels: {$4}}
    spec:
      domain:
        $2
        memory: {guest: $3}
        devices: {disks: [{name: root, disk: {bus: virtio}}]}
      volumes: [{name: root, containerDisk: {image: "quay.io/containerdisks/ubuntu:24.04"}}]
YAML
}
# Asks the API server to create it, but not to save it. Prints the answer.
ask() { vm_yaml "$@" | kubectl create --dry-run=server -f - 2>&1 || true; }
# How a VM that breaks both rules is answered right now. A changed policy needs a few seconds to take effect.
bad_vm_gets() { # Deny or Warn
  local out; out=$(ask badvm '' 1Gi '')
  case $1:$out in
    Deny:*denied*) return 0 ;;
    Warn:*denied*) return 1 ;;
    Warn:*vm-size*vm-app-label*|Warn:*vm-app-label*vm-size*) return 0 ;;
    *) return 1 ;;
  esac
}
took_effect() { wait_for 60 bad_vm_gets "$1" || { ask badvm '' 1Gi ''; die "The change has no effect yet. Look at: kubectl -n $NS logs deploy/kyverno-admission-controller --tail=40"; }; }
need_demo() { kubectl get ns demo >/dev/null 2>&1 || die "There is no namespace demo. Run ./04-demo.sh first."; }

case "${1:-}" in
install)
  need_demo
  command -v helm >/dev/null || brew install helm
  echo "== Kyverno, chart $CHART_VERSION (1-4 min the first time, it downloads images)"
  HERE=$PWD
  # From another folder on purpose: helm would take a local folder called kyverno/ for the chart
  (cd / && KUBECONFIG="${KUBECONFIG/#\~/$HOME}" \
    helm upgrade --install kyverno kyverno --repo "$CHART_REPO" --version $CHART_VERSION \
    -n $NS --create-namespace -f "$HERE/policies/values.yaml" ${EXTRA_VALUES:+-f "$EXTRA_VALUES"} --wait --timeout 10m >/dev/null) \
    || { kubectl -n $NS get pods -o wide; kubectl -n $NS get events --field-selector type=Warning | tail -8; exit 1; }
  kubectl -n $NS get pods -o wide

  echo "== policies, as warnings only"
  applied() { kubectl apply -f policies/vm-size.yaml -f policies/vm-app-label.yaml -f policies/image-tag.yaml; }
  wait_for 60 applied || die "Kyverno did not accept the policies."
  set_action Warn
  took_effect Warn
  echo "   this is what someone sees who creates a VM without CPUs and without the label app:"
  ask badvm '' 1Gi '' | sed 's/^/      /'
  echo; echo "Next: ./15-kyverno.sh report" ;;

report)
  kubectl get validatingpolicy $VM_POLICIES >/dev/null 2>&1 || die "Run ./15-kyverno.sh install first."
  echo "== waiting for Kyverno to look at every VM"
  VMS=$(kubectl get vm -A --no-headers 2>/dev/null | wc -l | tr -d ' ')
  all_seen() { [ "$(kubectl get policyreport -A -o jsonpath='{range .items[?(@.scope.kind=="VirtualMachine")]}{.scope.name}{"\n"}{end}' | grep -c .)" -ge "$VMS" ]; }
  # Kyverno starts a scan 30 seconds after a change
  wait_for 150 all_seen || echo "   not all of the $VMS VMs have a report yet, run this again in a minute"
  FOUND=$(kubectl get policyreport -A -o go-template='{{range .items}}{{$ns := .metadata.namespace}}{{$s := .scope}}{{range .results}}{{if or (eq .result "fail") (eq .result "error") (eq .result "warn")}}{{$s.kind}} {{$ns}}/{{$s.name}}|{{.policy}}|{{.message}}{{"\n"}}{{end}}{{end}}{{end}}' | sort)
  echo "== $VMS VMs checked. What breaks a rule:"
  if [ -z "$FOUND" ]; then echo "   nothing"; else echo "$FOUND" | awk -F'|' '{printf "   %s\n      %s: %s\n", $1, $2, $3}'; fi
  echo; echo "Nothing was changed. After a fix, Kyverno needs up to a minute to look again."
  echo "Next: ./15-kyverno.sh enforce" ;;

enforce)
  need_demo
  set_action Deny
  took_effect Deny
  echo "New VMs that break a rule are refused now, and so are changes that make a VM break one."
  echo "Running VMs stay as they are. Next: ./15-kyverno.sh test" ;;

warn)
  need_demo
  set_action Warn
  took_effect Warn
  echo "The policies only warn now." ;;

test)
  for p in $VM_POLICIES; do [ "$(action "$p")" = Deny ] || die "The policies only warn. Run ./15-kyverno.sh enforce first."; done
  need_demo
  FAIL=0
  ok()  { echo "   -> PASS: $1"; }
  bad() { echo "   -> FAIL: $1"; FAIL=1; }
  refused() { # $1 text the refusal must contain, then the VM
    local want=$1 out; shift; out=$(ask "$@")
    case $out in *denied*"$want"*) ok "refused: ${out##*denied the request: }" ;; *) echo "$out" | sed 's/^/      /'; bad "not refused by the policy" ;; esac
  }
  accepted() { case $(ask "$@") in *"created (server dry run)"*) return 0 ;; *) return 1 ;; esac; }
  echo "== 1) VMs that break a rule (nothing is created, the API server is only asked)"
  refused "label app"       nolabel 'cpu: {cores: 1}'  1Gi ''
  refused "how many CPUs"   nocpu   ''                 1Gi 'app: nocpu'
  refused "16 CPUs"         bigvm   'cpu: {cores: 16}' 1Gi 'app: bigvm'
  refused "64Gi of memory"  hugemem 'cpu: {cores: 1}'  64Gi 'app: hugemem'

  echo "== 2) a VM that follows the rules"
  if accepted goodvm 'cpu: {cores: 2}' 2Gi 'app: goodvm'; then ok "accepted"; else ask goodvm 'cpu: {cores: 2}' 2Gi 'app: goodvm'; bad "a good VM was refused"; fi

  echo "== 3) an exception for one VM, demo/bigvm"
  trap 'kubectl delete -f policies/exception-bigvm.yaml --ignore-not-found >/dev/null' EXIT
  kubectl apply -f policies/exception-bigvm.yaml >/dev/null
  if wait_for 60 accepted bigvm 'cpu: {cores: 16}' 1Gi 'app: bigvm'; then ok "bigvm may have 16 CPUs now"; else ask bigvm 'cpu: {cores: 16}' 1Gi 'app: bigvm'; bad "the exception had no effect"; fi
  refused "16 CPUs" othervm 'cpu: {cores: 16}' 1Gi 'app: othervm'
  kubectl delete -f policies/exception-bigvm.yaml >/dev/null
  gone() { ! accepted bigvm 'cpu: {cores: 16}' 1Gi 'app: bigvm'; }
  if wait_for 60 gone; then ok "exception removed, bigvm is refused again"; else bad "bigvm is still accepted"; fi

  echo "== 4) the VMs you already have can still be stopped and started"
  for vm in $(kubectl get vm -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}'); do
    if OUT=$(kubectl -n "${vm%/*}" patch vm "${vm#*/}" --dry-run=server --type merge -p '{"spec":{"runStrategy":"Halted"}}' 2>&1); then ok "$vm"
    else echo "$OUT"; bad "$vm could not be stopped"; fi
  done

  echo "== 5) the VM files in this repo follow the rules, so Argo CD can keep applying them"
  file_ok() { # $1 file, $2 namespace. Under a new name, so that it counts as a new VM
    kubectl get ns "$2" >/dev/null 2>&1 || { echo "   no namespace $2, skipping $1"; return 0; }
    local out
    if out=$(sed 's/^  name: .*/  name: policy-check/' "$1" | kubectl -n "$2" create --dry-run=server -f - 2>&1); then ok "$1"
    else echo "$out" | sed 's/^/      /'; bad "$1 would be refused"; fi
  }
  for f in gitops/vms/*.yaml; do file_ok "$f" vms; done
  file_ok demo/61-dbvm-spiffe.yaml demo
  exit $FAIL ;;

ui)
  kubectl get validatingpolicy $VM_POLICIES >/dev/null 2>&1 || die "Run ./15-kyverno.sh install first."
  # Three pods: one reads the reports, one the policies, one is the page
  if [ "$(kubectl -n $NS get deploy policy-reporter policy-reporter-kyverno-plugin policy-reporter-ui -o jsonpath='{.items[*].status.availableReplicas}' 2>/dev/null)" != "1 1 1" ]; then
    command -v helm >/dev/null || brew install helm
    echo "== Policy Reporter, chart $UI_CHART_VERSION (1-3 min the first time, it downloads images)"
    HERE=$PWD
    (cd / && KUBECONFIG="${KUBECONFIG/#\~/$HOME}" \
      helm upgrade --install policy-reporter policy-reporter --repo "$UI_CHART_REPO" --version $UI_CHART_VERSION \
      -n $NS -f "$HERE/policies/ui-values.yaml" --wait --timeout 10m >/dev/null) \
      || { kubectl -n $NS get pods -o wide; kubectl -n $NS get events --field-selector type=Warning | tail -8; exit 1; }
  fi
  kubectl -n $NS port-forward svc/policy-reporter-ui "$UI_PORT:8080" >/dev/null & PF=$!
  trap 'kill $PF 2>/dev/null || true' EXIT
  sleep 3
  kill -0 $PF 2>/dev/null || die "Port $UI_PORT is taken. Try: UI_PORT=8110 ./15-kyverno.sh ui"
  cat <<MSG

  Policy Reporter   http://localhost:$UI_PORT

Ctrl+C stops the page. Its pods keep running until ./15-kyverno.sh ui-off
MSG
  if command -v open >/dev/null; then open "http://localhost:$UI_PORT"; fi
  wait $PF ;;

ui-off)
  helm -n $NS uninstall policy-reporter --ignore-not-found --wait --timeout 3m
  echo "The web page is gone. Kyverno, the policies and the reports are untouched." ;;

status)
  kubectl -n $NS get pods -o wide
  echo "== policies"; kubectl get validatingpolicies
  for p in $VM_POLICIES; do echo "   $p: $(action "$p")"; done
  echo "== exceptions"; kubectl -n $NS get policyexceptions.policies.kyverno.io ;;

uninstall)
  echo "== policies first, so nothing is refused any more"
  if kubectl get crd validatingpolicies.policies.kyverno.io >/dev/null 2>&1; then
    kubectl -n $NS delete policyexceptions.policies.kyverno.io --all
    kubectl delete -f policies/vm-size.yaml -f policies/vm-app-label.yaml -f policies/image-tag.yaml --ignore-not-found
  fi
  helm -n $NS uninstall policy-reporter --ignore-not-found --wait --timeout 3m
  helm -n $NS uninstall kyverno --ignore-not-found --wait --timeout 5m
  # Kyverno removes these itself, unless it was broken. A leftover would block every new VM.
  kubectl delete validatingwebhookconfigurations,mutatingwebhookconfigurations -l webhook.kyverno.io/managed-by=kyverno
  # The chart keeps the old policy types on purpose. This lab never used them.
  kubectl get crd -o name | grep -E '\.kyverno\.io$' | xargs kubectl delete --ignore-not-found || true
  kubectl delete ns $NS --ignore-not-found ;;

*) sed -n '2,11p' "$0"; exit 1 ;;
esac
