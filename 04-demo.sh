#!/usr/bin/env bash
# Demo: app pods + PostgreSQL in a KubeVirt VM + Cilium policies.
# Usage: ./04-demo.sh            deploy and test before and after the policy
#        ./04-demo.sh clean      delete the demo namespace
set -euo pipefail
cd "$(dirname "$0")"
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}
NS=demo

if [ "${1:-}" = clean ]; then kubectl delete ns $NS --wait; exit; fi

probe() { # $1 = pod name
  if kubectl -n $NS exec "$1" -- sh -c "PGPASSWORD=apppass timeout 5 psql -h db -U app -d appdb -tAc 'select body from notes limit 1'" 2>/dev/null; then
    echo "   -> $1: CONNECTED"
  else
    echo "   -> $1: BLOCKED / failed"
  fi
}

echo "== namespace, DB VM, apps"
kubectl create ns $NS --dry-run=client -o yaml | kubectl apply -f -
kubectl delete -f demo/30-policy.yaml --ignore-not-found >/dev/null
kubectl apply -f demo/10-dbvm.yaml -f demo/20-apps.yaml
kubectl -n $NS wait pod/web-client pod/intruder --for=condition=Ready --timeout=5m
kubectl -n $NS rollout status deploy/web --timeout=5m
kubectl -n $NS wait vmi/dbvm --for=create --timeout=2m
kubectl -n $NS wait vmi/dbvm --for=condition=Ready --timeout=10m

echo "== waiting for cloud-init to install PostgreSQL in the VM (2-5 min)"
for i in $(seq 1 60); do
  # wait until the app user and table exist, not just until the server is up
  kubectl -n $NS exec web-client -- sh -c "PGPASSWORD=apppass psql -h db -U app -d appdb -tAc 'select 1 from notes limit 1'" >/dev/null 2>&1 && break
  sleep 10; printf '.'
done; echo

echo "== BEFORE policy: everyone can reach the DB"
probe web-client; probe intruder

echo "== applying Cilium policies"
kubectl apply -f demo/30-policy.yaml
sleep 5

echo "== AFTER policy: only app=web can reach the DB"
probe web-client; probe intruder

echo "== L7 check on the web UI (GET allowed, DELETE denied by Cilium's proxy)"
for m in GET DELETE; do
  code=$(kubectl -n $NS exec intruder -- curl -s -o /dev/null -m 5 -w '%{http_code}' -X $m http://web:8080/ || true)
  echo "   -> $m /: HTTP $code"
done
cat <<MSG

Next:
  Web UI:      kubectl -n demo port-forward svc/web 8080:8080   then open http://localhost:8080
               (System PostgreSQL, server db, user app, password apppass, database appdb)
  VM console:  virtctl -n demo console dbvm   (ubuntu / ubuntu)
  Watch flows: ./05-hubble.sh
  Remove:      ./04-demo.sh clean
MSG
