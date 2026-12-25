#!/usr/bin/env bash
# Module 11: Prometheus and Grafana for the nodes and the KubeVirt VMs.
#   ./11-monitoring.sh install     Prometheus, Grafana, KubeVirt metrics, dashboard and alerts
#   ./11-monitoring.sh test        check that metrics from every part of the lab arrive
#   ./11-monitoring.sh open        open Grafana and Prometheus in the browser (Ctrl+C stops)
#   ./11-monitoring.sh load [sec]  keep dbvm's CPUs busy (default 240 s) and watch it in Grafana
#   ./11-monitoring.sh alert       pause testvm until an alert fires, then resume it
#   ./11-monitoring.sh status      pods, disk, failing targets, active alerts
#   ./11-monitoring.sh uninstall   remove it all, metrics history included
# Needs module 08 (local-path storage). "load" also needs dbstatus (07-policy.sh app).
set -euo pipefail
cd "$(dirname "$0")"
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}
export HOMEBREW_NO_AUTO_UPDATE=1
NS=monitoring
CHART_VERSION=96.9.5        # Prometheus 3.17, Grafana 13.4
CHART=${CHART:-kube-prometheus-stack}
CHART_REPO=https://prometheus-community.github.io/helm-charts
GRAFANA_PORT=${GRAFANA_PORT:-3000}
PROM_PORT=${PROM_PORT:-9090}
KV_MONITOR=prometheus-kubevirt-rules   # KubeVirt's name for its ServiceMonitor

die() { echo "$*" >&2; exit 1; }
# Ask Prometheus. Prints one "{labels} => value @[time]" line per result.
prom() { kubectl -n $NS exec prometheus-kps-prometheus-0 -c prometheus -- /bin/promtool query instant http://localhost:9090 "$1"; }
value() { prom "$1" | sed -n 's/.*=> \([^ ]*\) @.*/\1/p' | head -1; }

why_not_ready() {
  echo "!! Not everything started. Pods that are not running, and recent warnings:"
  kubectl -n $NS get pods -o wide | grep -v Running || true
  kubectl -n $NS get events --field-selector type=Warning --sort-by=.lastTimestamp | tail -8
  echo "!! What the worker has already promised to pods:"
  kubectl describe node lima-worker 2>/dev/null | sed -n '/Allocated resources:/,/Events:/p'
}

case "${1:-}" in
install)
  kubectl get storageclass local-path >/dev/null 2>&1 || die "No local-path StorageClass. Run ./08-cdi.sh install first."
  command -v helm >/dev/null || brew install helm
  echo "== Prometheus and Grafana, chart $CHART_VERSION (3-8 min the first time, it downloads images)"
  if [ -d "$CHART" ]; then SRC=(); else SRC=(--repo "$CHART_REPO" --version "$CHART_VERSION"); fi
  helm upgrade --install monitoring "$CHART" ${SRC[@]+"${SRC[@]}"} -n $NS --create-namespace \
    -f monitoring/values.yaml ${EXTRA_VALUES:+-f "$EXTRA_VALUES"} --hide-notes --wait --timeout 15m \
    || { why_not_ready; exit 1; }
  kubectl -n $NS wait pod/prometheus-kps-prometheus-0 --for=create --timeout=2m >/dev/null
  kubectl -n $NS wait pod/prometheus-kps-prometheus-0 --for=condition=Ready --timeout=10m || { why_not_ready; exit 1; }

  echo "== lab dashboard and alerts"
  kubectl -n $NS create configmap kubelab-dashboard --from-file=monitoring/kubelab-dashboard.json \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n $NS label configmap kubelab-dashboard grafana_dashboard=1 --overwrite >/dev/null
  kubectl apply -f monitoring/alerts.yaml

  echo "== telling KubeVirt where Prometheus is (running VMs are not touched)"
  # virt-operator then creates its own ServiceMonitor, alert rules and access for this account.
  kubectl -n kubevirt patch kubevirt kubevirt --type=merge \
    -p "{\"spec\":{\"monitorNamespace\":\"$NS\",\"monitorAccount\":\"prometheus-k8s\"}}"
  if ! kubectl -n $NS wait servicemonitor/$KV_MONITOR --for=create --timeout=3m 2>/dev/null; then
    echo "   not there yet, restarting virt-operator so it looks again"
    kubectl -n kubevirt rollout restart deploy/virt-operator
    kubectl -n kubevirt rollout status deploy/virt-operator --timeout=5m
    kubectl -n $NS wait servicemonitor/$KV_MONITOR --for=create --timeout=5m \
      || die "KubeVirt did not create its ServiceMonitor. Look at: kubectl -n kubevirt logs deploy/virt-operator --tail=40"
  fi
  kubectl -n kubevirt wait kubevirt/kubevirt --for=condition=Available --timeout=10m
  kubectl -n $NS get pods -o wide
  echo; echo "Next: ./11-monitoring.sh test" ;;

test)
  FAIL=0
  ok()  { echo "   -> PASS: $1"; }
  bad() { echo "   -> FAIL: $1"; FAIL=1; }
  echo "== 1) KubeVirt is being scraped (new targets can take 2 minutes)"
  for i in $(seq 1 24); do
    [ -n "$(value 'kubevirt_vmi_cpu_usage_seconds_total')" ] && break
    sleep 5
  done
  prom 'sum by (container) (up{namespace="kubevirt"})' | sed 's/^/      /'
  if [ "$(value 'count(up{namespace="kubevirt",container="virt-handler"} == 1)')" ]; then ok "virt-handler answers"; else bad "no metrics from virt-handler"; fi
  echo "== 2) every node reports its CPU, memory and disk"
  WANT=$(kubectl get nodes --no-headers | wc -l | tr -d ' ')
  GOT=$(value 'count(node_memory_MemAvailable_bytes)')
  if [ "$GOT" = "$WANT" ]; then ok "$GOT of $WANT nodes"; else bad "${GOT:-0} of $WANT nodes"; fi
  echo "== 3) every running VM has metrics"
  for vm in $(kubectl get vmi -A -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}'); do
    CPU=$(value "sum(rate(kubevirt_vmi_cpu_usage_seconds_total{namespace=\"${vm%/*}\",name=\"${vm#*/}\"}[2m]))")
    MEM=$(value "sum(kubevirt_vmi_memory_domain_bytes{namespace=\"${vm%/*}\",name=\"${vm#*/}\"}) / 1024 / 1024")
    if [ -n "$MEM" ]; then ok "$vm: using ${CPU:-(needs a minute more)} CPU cores, has $MEM MiB"; else bad "$vm has no metrics"; fi
  done
  echo "== 4) no target is failing"
  DOWN=$(prom 'up == 0')
  if [ -z "$DOWN" ]; then ok "$(value 'count(up)') targets, all up"; else echo "$DOWN" | sed 's/^/      /'; bad "these targets don't answer"; fi
  echo "== 5) Grafana has the lab dashboard, Prometheus has the lab alerts"
  if kubectl -n $NS exec deploy/grafana -c grafana-sc-dashboard -- ls /tmp/dashboards | grep -q kubelab; then ok "dashboard loaded"; else bad "dashboard missing"; fi
  if [ -n "$(value 'prometheus_rule_group_rules{rule_group=~".*kubelab.*"}')" ]; then ok "alerts loaded"; else bad "alerts missing"; fi
  exit $FAIL ;;

open)
  kubectl -n $NS port-forward svc/grafana "$GRAFANA_PORT:80" >/dev/null & P1=$!
  kubectl -n $NS port-forward svc/kps-prometheus "$PROM_PORT:9090" >/dev/null & P2=$!
  trap 'kill $P1 $P2 2>/dev/null || true' EXIT
  sleep 3
  kill -0 $P1 2>/dev/null || die "Port $GRAFANA_PORT is taken. Try: GRAFANA_PORT=3001 ./11-monitoring.sh open"
  kill -0 $P2 2>/dev/null || die "Port $PROM_PORT is taken. Try: PROM_PORT=9091 ./11-monitoring.sh open"
  cat <<MSG

  Grafana      http://localhost:$GRAFANA_PORT/d/kubelab
               user      admin
               password  $(kubectl -n $NS get secret grafana -o go-template='{{index .data "admin-password" | base64decode}}')
  Prometheus   http://localhost:$PROM_PORT/alerts

  Leave this running, and use another tab for: ./11-monitoring.sh load
MSG
  command -v open >/dev/null && open "http://localhost:$GRAFANA_PORT/d/kubelab"
  wait ;;

load)
  SECS=${2:-240}
  case $SECS in *[!0-9]*|'') die "usage: $0 load [seconds]" ;; esac
  kubectl -n demo get deploy dbstatus >/dev/null 2>&1 || die "dbstatus is not deployed. Run ./07-policy.sh app first."
  echo "== two heavy, read-only queries on dbvm for $SECS s, sent from dbstatus"
  echo "   Watch 'VM CPU' in Grafana. After about 2.5 minutes the alert KubelabVMHighCPU fires."
  # dbstatus's own login, so this works with the password and with SPIRE certificates.
  kubectl -n demo exec deploy/dbstatus -c app -- python -c '
import os, sys, threading, psycopg
dsn = os.environ.get("DSN", "host=db dbname=appdb user=app password=apppass connect_timeout=5")
ms = int(sys.argv[1]) * 1000
errors = []
def burn():
    try:
        with psycopg.connect(dsn) as c:
            c.execute("set max_parallel_workers_per_gather = 0")
            c.execute(f"set statement_timeout = {ms}")
            c.execute("select count(*) from generate_series(1, 1000000) a, generate_series(1, 1000000) b")
    except psycopg.errors.QueryCanceled:
        pass                      # the timeout is how this ends
    except Exception as e:
        errors.append(str(e))
threads = [threading.Thread(target=burn) for _ in range(2)]
[t.start() for t in threads]; [t.join() for t in threads]
if errors: sys.exit("could not run the load: " + errors[0])' "$SECS" \
    || die "If the DB timed out, the Cilium policy may be on. Run ./07-policy.sh off"
  echo "   done" ;;

alert)
  VM=testvm VM_NS=default
  [ "$(kubectl -n $VM_NS get vmi $VM -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ] \
    || die "$VM is not running. Start it with: virtctl start $VM"
  echo "== pausing $VM (its memory and disk are kept)"
  trap 'echo "== resuming $VM"; virtctl -n $VM_NS unpause vm $VM' EXIT
  virtctl -n $VM_NS pause vm $VM
  printf '   waiting for the alert (about 2 min)'
  for i in $(seq 1 30); do
    if [ -n "$(value "ALERTS{alertname=\"KubelabVMNotRunning\",name=\"$VM\",alertstate=\"firing\"}")" ]; then
      echo; echo "   -> PASS: KubelabVMNotRunning fired for $VM. It clears within 2 minutes of the resume."; exit 0
    fi
    sleep 10; printf '.'
  done
  echo; echo "   -> FAIL: no alert after 5 minutes"; exit 1 ;;

status)
  kubectl -n $NS get pods,pvc -o wide
  echo "== failing targets (empty is good)"; prom 'up == 0'
  # Watchdog always fires, to prove alerting works. InfoInhibitor only mutes others.
  echo "== active alerts"; prom 'sort_desc(count by (alertname, severity, namespace, name) (ALERTS{alertstate="firing",alertname!~"Watchdog|InfoInhibitor"}))' ;;

uninstall)
  echo "== disconnecting KubeVirt"
  kubectl -n kubevirt patch kubevirt kubevirt --type=merge -p '{"spec":{"monitorNamespace":null,"monitorAccount":null}}'
  kubectl delete -f monitoring/alerts.yaml --ignore-not-found
  # Prometheus first, while its operator still runs: only the operator can clear the finalizer.
  kubectl -n $NS delete prometheus --all --timeout=3m
  helm -n $NS uninstall monitoring --wait --timeout 5m
  kubectl delete ns $NS
  echo "The Prometheus CRDs stay, because KubeVirt and CDI may still have objects of those kinds." ;;

*) sed -n '2,10p' "$0"; exit 1 ;;
esac
