#!/usr/bin/env bash
# Toggle the DB policy and watch the dbstatus app react.
#   ./07-policy.sh app       deploy the dbstatus app and open it at http://localhost:8090
#   ./07-policy.sh on        apply policy: only app=web may reach the DB (dbstatus goes RED)
#   ./07-policy.sh off       remove policy: everyone may reach the DB (dbstatus goes GREEN)
#   ./07-policy.sh allow     policy on, but also allow app=dbstatus (GREEN with policy on)
#   ./07-policy.sh status    show which policies are active
set -euo pipefail
cd "$(dirname "$0")"
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}

case "${1:-status}" in
  app)
    kubectl apply -f demo/40-dbstatus-app.yaml
    kubectl -n demo rollout status deploy/dbstatus --timeout=5m
    echo "Open http://localhost:8090 (Ctrl+C stops the port-forward)"
    (sleep 2; open http://localhost:8090 2>/dev/null || true) &
    kubectl -n demo port-forward svc/dbstatus 8090:8000 ;;
  on)
    kubectl -n demo delete cnp db-allow-dbstatus --ignore-not-found
    kubectl apply -f demo/30-policy.yaml ;;
  off)
    kubectl -n demo delete cnp db-only-from-web db-allow-dbstatus --ignore-not-found ;;
  allow)
    kubectl apply -f demo/30-policy.yaml
    kubectl apply -f - <<'YAML'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: db-allow-dbstatus, namespace: demo}
spec:
  endpointSelector: {matchLabels: {app: db}}
  ingress:
  - fromEndpoints: [{matchLabels: {app: dbstatus}}]
    toPorts: [{ports: [{port: "5432", protocol: TCP}]}]
YAML
    ;;
  status) kubectl -n demo get cnp ;;
  *) sed -n '2,8p' "$0"; exit 1 ;;
esac
