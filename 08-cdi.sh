#!/usr/bin/env bash
# Module 08: CDI + persistent storage, so the database survives a VM restart.
#   ./08-cdi.sh install   local-path StorageClass (default) + CDI operator
#   ./08-cdi.sh db        replace dbvm with the persistent version (demo/50-dbvm-persistent.yaml)
#   ./08-cdi.sh test      write a row, restart the VM, read the row back
#   ./08-cdi.sh status    show CDI, StorageProfile, DataVolumes, PVCs and where the data lives
# Needs ./04-demo.sh to have run (namespace demo, web-client pod, db Service).
# Pin versions with LP_VERSION=v0.0.xx CDI_VERSION=v1.xx.y if "latest" misbehaves.
set -euo pipefail
cd "$(dirname "$0")"
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}
NS=demo

latest() { basename "$(curl -fsS -o /dev/null -w '%{redirect_url}' "https://github.com/$1/releases/latest")"; }
psql_q() { kubectl -n $NS exec web-client -- sh -c "PGPASSWORD=apppass psql -h db -U app -d appdb -tAc \"$1\""; }
wait_db() {
  kubectl -n $NS wait vmi/dbvm --for=create --timeout=5m >/dev/null
  kubectl -n $NS wait vmi/dbvm --for=condition=Ready --timeout=15m >/dev/null
  printf '   waiting for PostgreSQL'
  for i in $(seq 1 90); do psql_q 'select 1 from notes limit 1' >/dev/null 2>&1 && { echo ' up'; return; }; sleep 10; printf '.'; done
  echo; echo "PostgreSQL did not come up. Try: virtctl -n $NS console dbvm" >&2; exit 1
}

case "${1:-}" in
install)
  LP=${LP_VERSION:-$(latest rancher/local-path-provisioner)}
  echo "== local-path-provisioner $LP (node-local disks under /opt/local-path-provisioner)"
  kubectl apply -f "https://raw.githubusercontent.com/rancher/local-path-provisioner/${LP}/deploy/local-path-storage.yaml"
  kubectl -n local-path-storage rollout status deploy/local-path-provisioner --timeout=5m
  kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'

  CDI=${CDI_VERSION:-$(latest kubevirt/containerized-data-importer)}
  echo "== CDI $CDI"
  kubectl apply --server-side --force-conflicts -f "https://github.com/kubevirt/containerized-data-importer/releases/download/${CDI}/cdi-operator.yaml"
  kubectl -n cdi rollout status deploy/cdi-operator --timeout=5m
  kubectl apply -f "https://github.com/kubevirt/containerized-data-importer/releases/download/${CDI}/cdi-cr.yaml"
  kubectl wait cdi cdi --for=condition=Available --timeout=15m
  kubectl -n cdi get pods -o wide
  kubectl get storageclass
  echo; echo "Next: ./08-cdi.sh db" ;;

db)
  kubectl get ns $NS >/dev/null || { echo "run ./04-demo.sh first" >&2; exit 1; }
  # Only replace dbvm if it is the old containerDisk version (no dataVolumeTemplates).
  # Re-running this is safe and keeps the persistent disks.
  if kubectl -n $NS get vm dbvm >/dev/null 2>&1 && \
     [ -z "$(kubectl -n $NS get vm dbvm -o jsonpath='{.spec.dataVolumeTemplates}')" ]; then
    # The disks belong to the VM object, so deleting the VM would delete them too.
    DISKS=$(kubectl -n $NS get pvc dbvm-root dbvm-pgdata --ignore-not-found -o name)
    if [ -n "$DISKS" ]; then
      FILE=demo/50-dbvm-persistent.yaml
      [ -z "$(kubectl -n $NS get secret dbvm-spiffe --ignore-not-found -o name)" ] || FILE=demo/61-dbvm-spiffe.yaml
      echo "dbvm runs without its persistent disks, but they still exist. Replacing dbvm would delete them, so nothing was changed." >&2
      echo "To give dbvm its disks back:  kubectl apply -f $FILE && virtctl -n $NS restart dbvm" >&2
      exit 1
    fi
    echo "== removing the old containerDisk dbvm (its data was never persistent anyway)"
    kubectl -n $NS delete vm dbvm --wait
    kubectl -n $NS wait vmi/dbvm --for=delete --timeout=3m 2>/dev/null || true
  fi
  echo "== creating dbvm with CDI DataVolumes"
  kubectl apply -f demo/50-dbvm-persistent.yaml
  # virt-controller creates the DVs from dataVolumeTemplates a moment after the VM,
  # so wait for them to exist before waiting on their condition.
  kubectl -n $NS wait dv/dbvm-root dv/dbvm-pgdata --for=create --timeout=2m
  echo "== watch the import in another tab:  kubectl -n $NS get dv,pvc,pods -w"
  kubectl -n $NS get dv
  echo "   waiting for dbvm-root import (download + qcow2->raw convert, 2-10 min)"
  kubectl -n $NS wait dv/dbvm-root dv/dbvm-pgdata --for=condition=Ready --timeout=30m
  kubectl -n $NS get dv,pvc
  echo "== booting, then cloud-init formats the data disk and installs PostgreSQL (3-6 min)"
  wait_db
  psql_q 'select id, body, created_at from notes'
  echo; echo "Next: ./08-cdi.sh test" ;;

test)
  MARK="written $(date '+%H:%M:%S') before restart"
  echo "== 1) write a row";               psql_q "insert into notes(body) values ('$MARK')"
  OLD_POD=$(kubectl -n $NS get pod -l kubevirt.io/domain=dbvm -o jsonpath='{.items[0].metadata.name}')
  OLD_UID=$(kubectl -n $NS get vmi dbvm -o jsonpath='{.metadata.uid}')
  echo "   launcher pod $OLD_POD, VMI uid $OLD_UID"
  echo "== 2) virtctl restart dbvm (the VMI and its pod are deleted and recreated)"
  virtctl -n $NS restart dbvm
  for i in $(seq 1 60); do  # wait until a VMI with a new uid exists
    [ "$(kubectl -n $NS get vmi dbvm -o jsonpath='{.metadata.uid}' 2>/dev/null)" != "$OLD_UID" ] && break; sleep 3
  done
  wait_db
  NEW_POD=$(kubectl -n $NS get pod -l kubevirt.io/domain=dbvm -o jsonpath='{.items[0].metadata.name}')
  NEW_UID=$(kubectl -n $NS get vmi dbvm -o jsonpath='{.metadata.uid}')
  echo "   launcher pod $NEW_POD, VMI uid $NEW_UID  (new pod, new VMI)"
  echo "== 3) read it back"
  psql_q 'select id, body, created_at from notes order by id'
  if psql_q "select count(*) from notes where body='$MARK'" | grep -q '^1$'; then
    echo "   -> PASS: the row survived the restart"
  else
    echo "   -> FAIL: the row is gone"; exit 1
  fi ;;

status)
  kubectl get cdi cdi -o jsonpath='{"CDI "}{.status.observedVersion}{" phase="}{.status.phase}{"\n"}'
  echo "== StorageProfile for local-path (CDI's view of what the class can do)"
  kubectl get storageprofile local-path -o jsonpath='{.status.claimPropertySets}{"\n"}' || true
  echo "== DataVolumes / PVCs / PVs"
  kubectl -n $NS get dv,pvc
  kubectl get pv -o custom-columns=PV:.metadata.name,CLAIM:.spec.claimRef.name,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0],PATH:.spec.hostPath.path
  echo "== on the node: the VM disks are plain files"
  NODE=$(kubectl -n $NS get vmi dbvm -o jsonpath='{.status.nodeName}' 2>/dev/null || echo worker)
  NODE=${NODE#lima-}   # k8s node lima-worker -> Lima instance worker
  limactl shell "$NODE" -- sudo sh -c 'ls -lsh /opt/local-path-provisioner/*/ 2>/dev/null' || true ;;

*) sed -n '2,9p' "$0"; exit 1 ;;
esac
