#!/usr/bin/env bash
# Module 13: Argo CD. VMs are created, changed and repaired from the kubelab repo on GitHub.
#   ./13-argocd.sh install    Argo CD, and the VMs in gitops/vms/ (creates the VM gitvm)
#   ./13-argocd.sh test       stop gitvm by hand and check that Argo CD starts it again
#   ./13-argocd.sh dbvm       also show the database VM in Argo CD: manual sync only, no restart
#   ./13-argocd.sh open       open Argo CD and gitvm's web page in the browser (Ctrl+C stops)
#   ./13-argocd.sh status     applications, and which objects differ from Git
#   ./13-argocd.sh uninstall  remove gitvm and Argo CD. dbvm keeps running
# Argo CD reads GitHub, not this folder. A change counts once it is on the main branch.
# To use another branch or a fork: REVISION=my-branch REPO=https://github.com/me/kubelab ./13-argocd.sh install
set -euo pipefail
cd "$(dirname "$0")"
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}
export HOMEBREW_NO_AUTO_UPDATE=1
NS=argocd
CHART_VERSION=10.20.14      # Argo CD 3.6.7
CHART=${CHART:-argo-cd}
CHART_REPO=https://argoproj.github.io/argo-helm
REPO=${REPO:-https://github.com/rajeev00723/kubelab}
REVISION=${REVISION:-main}
UI_PORT=${UI_PORT:-8096}
PAGE_PORT=${PAGE_PORT:-8097}

die() { echo "$*" >&2; exit 1; }
app() { kubectl -n $NS get application "$1" -o jsonpath="{$2}" 2>/dev/null || true; }
vm()  { kubectl -n "$1" get vm "$2" -o jsonpath="{$3}"; }
uid() { kubectl -n "$1" get vmi "$2" -o jsonpath='{.metadata.uid}' 2>/dev/null || true; }
apply_app() { # $1 = file. Point it at the chosen repo and branch
  sed -e "s#https://github.com/rajeev00723/kubelab#$REPO#" -e "s#targetRevision: main#targetRevision: $REVISION#" "$1" | kubectl apply -f -
}
# Is this path on GitHub? Prints the file.
from_git() { curl -fsSL "${REPO/github.com/raw.githubusercontent.com}/$1/$2"; }
page() { kubectl -n demo exec web-client -- curl -s -m 4 http://gitvm.vms/ 2>/dev/null || true; }
why() {
  echo "!! Argo CD says about $1: sync=$(app "$1" .status.sync.status) health=$(app "$1" .status.health.status)"
  app "$1" '.status.conditions[*].message'; echo
  app "$1" '.status.operationState.message'; echo
}
wait_for() { # $1 seconds, then a command that must succeed
  local end=$((SECONDS + $1)); shift
  until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 3; done
}
is_synced() { [ "$(app "$1" .status.sync.status)" = Synced ]; }

case "${1:-}" in
install)
  from_git "$REVISION" gitops/vms/gitvm.yaml >/dev/null \
    || die "gitops/vms/gitvm.yaml is not on the branch '$REVISION' of $REPO. Merge module 13 first."
  command -v helm >/dev/null || brew install helm
  echo "== Argo CD, chart $CHART_VERSION (2-5 min the first time, it downloads images)"
  if [ -d "$CHART" ]; then SRC=(); else SRC=(--repo "$CHART_REPO" --version "$CHART_VERSION"); fi
  helm upgrade --install argocd "$CHART" ${SRC[@]+"${SRC[@]}"} -n $NS --create-namespace \
    -f argocd/values.yaml ${EXTRA_VALUES:+-f "$EXTRA_VALUES"} --hide-notes --wait --timeout 10m \
    || { kubectl -n $NS get pods -o wide; kubectl -n $NS get events --field-selector type=Warning | tail -8; exit 1; }
  kubectl -n $NS get pods -o wide

  echo "== handing gitops/vms/ to Argo CD"
  apply_app argocd/lab-vms.yaml
  wait_for 180 is_synced lab-vms || { why lab-vms; exit 1; }
  kubectl -n vms wait vm/gitvm --for=create --timeout=1m >/dev/null
  echo "== Argo CD created gitvm, it is booting (1-3 min)"
  kubectl -n vms wait vm/gitvm --for=condition=Ready --timeout=10m || { kubectl -n vms get vm,vmi,pods; exit 1; }
  kubectl -n $NS get applications
  echo; echo "Next: ./13-argocd.sh test" ;;

test)
  FAIL=0
  ok()  { echo "   -> PASS: $1"; }
  bad() { echo "   -> FAIL: $1"; FAIL=1; }
  DB_BEFORE=$(uid demo dbvm)

  echo "== 1) gitvm matches Git"
  if wait_for 90 is_synced lab-vms; then ok "in sync with commit $(app lab-vms .status.sync.revision | cut -c1-7)"; else why lab-vms; bad "not in sync"; fi

  echo "== 2) gitvm serves the page from Git (its first boot takes a few minutes)"
  has_page() { case $(page) in *"from Git"*) return 0 ;; *) return 1 ;; esac; }
  if wait_for 300 has_page; then ok "the page says: $(page)"; else bad "no page from gitvm. Look inside: virtctl -n vms console gitvm (ubuntu / ubuntu)"; fi

  echo "== 3) stop gitvm by hand: virtctl stop gitvm"
  # Every change to the spec raises "generation": one for the stop, one more when Argo CD undoes it.
  GEN=$(vm vms gitvm .metadata.generation)
  virtctl -n vms stop gitvm
  repaired() { [ "$(vm vms gitvm .metadata.generation)" -ge $((GEN + 2)) ] && [ "$(vm vms gitvm .spec.runStrategy)" = Always ]; }
  T=$SECONDS
  if wait_for 180 repaired; then ok "Argo CD set runStrategy back to Always after about $((SECONDS - T)) s"; else why lab-vms; bad "gitvm is still switched off"; fi
  sleep 5
  if kubectl -n vms wait vm/gitvm --for=condition=Ready --timeout=5m >/dev/null; then ok "gitvm runs again"; else bad "gitvm did not come back"; fi

  echo "== 4) dbvm was left alone"
  if [ -z "$DB_BEFORE" ]; then echo "   dbvm is not running, nothing to check"
  elif [ "$(uid demo dbvm)" = "$DB_BEFORE" ]; then ok "dbvm did not restart"
  else bad "dbvm restarted during the test"; fi
  if [ -n "$(app dbvm .metadata.name)" ]; then
    if [ -z "$(app dbvm .spec.syncPolicy.automated)" ]; then ok "dbvm is on manual sync (now: $(app dbvm .status.sync.status))"
    else bad "automatic sync is on for dbvm. Turn it off: ./13-argocd.sh dbvm"; fi
  fi
  exit $FAIL ;;

dbvm)
  kubectl -n $NS get application lab-vms >/dev/null 2>&1 || die "Run ./13-argocd.sh install first."
  kubectl -n demo get vm dbvm >/dev/null 2>&1 || die "There is no dbvm. Argo CD would create an empty one, so stopping here."
  FILE=demo/61-dbvm-spiffe.yaml
  BEFORE=$(uid demo dbvm)
  echo "== showing dbvm to Argo CD (manual sync, so nothing changes yet)"
  apply_app argocd/dbvm.yaml
  kubectl -n $NS annotate application dbvm argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  compared() { [ -z "$(app dbvm '.metadata.annotations.argocd\.argoproj\.io/refresh')" ] && [ -n "$(app dbvm .status.sync.revision)" ]; }
  wait_for 120 compared || { why dbvm; exit 1; }
  if is_synced dbvm; then echo "   dbvm already matches Git"; exit; fi

  # Linking the VM to Argo CD needs one sync. Check first, against the exact commit that will be
  # synced, that it changes only annotations and nothing in the VM itself.
  SHA=$(app dbvm .status.sync.revision)
  TMP=$(mktemp); trap 'rm -f "$TMP"' EXIT
  from_git "$SHA" $FILE >"$TMP" || die "Could not read $FILE at commit $SHA from GitHub."
  grep -q 'Prune=false,Delete=false' "$TMP" || die "$FILE on GitHub lacks the delete protection. Is module 13 merged?"
  LIVE=$(vm demo dbvm .spec)
  WANT=$(kubectl apply --dry-run=server -f "$TMP" -o jsonpath='{.spec}')
  if [ "$LIVE" != "$WANT" ]; then
    { kubectl diff -f "$TMP" || true; } | grep -v '"apiVersion":"kubevirt.io/v1"'   # hide kubectl's one-line copy
    die "The running dbvm differs from $FILE (see above), so it was NOT synced. Nothing changed. Argo CD shows it as OutOfSync."
  fi
  echo "   the VM's spec is identical to Git, only annotations will be added"
  kubectl -n $NS patch application dbvm --type merge \
    -p "{\"operation\":{\"initiatedBy\":{\"username\":\"13-argocd.sh\"},\"sync\":{\"revision\":\"$SHA\"}}}" >/dev/null
  wait_for 120 is_synced dbvm || { why dbvm; exit 1; }
  [ "$(vm demo dbvm .spec)" = "$LIVE" ] || die "Unexpected: dbvm's spec changed. Look at: kubectl -n demo get vm dbvm -o yaml"
  [ "$(uid demo dbvm)" = "$BEFORE" ] || die "Unexpected: dbvm restarted. Look at: kubectl -n demo get vm,vmi"
  echo "   -> dbvm is in Argo CD. Same spec, no restart, manual sync"
  kubectl -n $NS get applications ;;

open)
  pids=()
  trap 'kill ${pids[*]} 2>/dev/null' EXIT
  kubectl -n $NS port-forward svc/argocd-server "$UI_PORT:80" >/dev/null & pids+=($!)
  virtctl -n vms port-forward vm/gitvm "$PAGE_PORT:8000" >/dev/null 2>&1 & pids+=($!)
  sleep 3
  cat <<MSG

  Argo CD       http://localhost:$UI_PORT   user admin, password $(kubectl -n $NS get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)
  gitvm's page  http://localhost:$PAGE_PORT   (if it stops after a VM restart, run "open" again)
  Change it     $REPO/edit/$REVISION/gitops/vms/gitvm.yaml

Ctrl+C stops both.
MSG
  command -v open >/dev/null && open "http://localhost:$UI_PORT"
  wait ;;

status)
  kubectl -n $NS get applications -o custom-columns='APP:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,AUTO:.spec.syncPolicy.automated.selfHeal,COMMIT:.status.sync.revision'
  for a in lab-vms dbvm; do
    app "$a" "range .status.resources[?(@.status==\"OutOfSync\")]}   $a: {.kind}/{.name} differs from Git{\"\\n\"}{end"
  done
  kubectl -n vms get vm,vmi
  echo "== changed in Git, but waiting for a restart of the VM"
  kubectl get vm -A -o go-template='{{range .items}}{{$m := .metadata}}{{range .status.conditions}}{{if and (eq .type "RestartRequired") (eq .status "True")}}   {{$m.namespace}}/{{$m.name}}: virtctl -n {{$m.namespace}} restart {{$m.name}}{{"\n"}}{{end}}{{end}}{{end}}' ;;

uninstall)
  echo "== gitvm and everything else from gitops/vms/"
  kubectl -n $NS delete application lab-vms --ignore-not-found --timeout=5m
  kubectl delete ns vms --ignore-not-found
  echo "== letting go of dbvm (it keeps running)"
  kubectl -n $NS delete application dbvm --ignore-not-found
  kubectl -n demo annotate vm dbvm argocd.argoproj.io/tracking-id- 2>/dev/null || true
  echo "== Argo CD"
  helm -n $NS uninstall argocd --wait
  kubectl delete crd applications.argoproj.io applicationsets.argoproj.io appprojects.argoproj.io --ignore-not-found
  kubectl delete ns $NS --ignore-not-found ;;

*) sed -n '2,11p' "$0"; exit 1 ;;
esac
