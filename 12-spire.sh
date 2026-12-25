#!/usr/bin/env bash
# Module 12: SPIFFE/SPIRE. Workloads log in to PostgreSQL with short-lived certificates.
#   ./12-spire.sh install    SPIRE server, node agent, CSI driver, and the identities
#   ./12-spire.sh vm         SPIRE agent inside dbvm + certificate login (restarts dbvm)
#   ./12-spire.sh app        dbstatus: swap the password for a certificate
#   ./12-spire.sh test       prove who gets in and who doesn't
#   ./12-spire.sh gui        the same test as a live web page, with buttons
#   ./12-spire.sh lock       certificate only, passwords stop working (restarts dbvm)
#   ./12-spire.sh unlock     accept the password again on non-TLS connections (restarts dbvm)
#   ./12-spire.sh status     agents, entries, certificates
#   ./12-spire.sh uninstall  put dbvm and dbstatus back to passwords, remove SPIRE
# Needs module 08 (local-path storage and the persistent dbvm) and dbstatus (07-policy.sh app).
# If the lab was off for weeks and dbvm can't get a certificate, run "vm" again.
set -euo pipefail
cd "$(dirname "$0")"
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}
export HOMEBREW_NO_AUTO_UPDATE=1
NS=demo
SPIRE_NS=spire-system
CHART_VERSION=0.31.2        # deploys SPIRE 1.16.1
CRDS_VERSION=0.6.1
CHART_REPO=https://spiffe.github.io/helm-charts-hardened/
CA_DIR=.spire-ca            # enrollment CA for the VM's agent. Holds private keys, in .gitignore

die() { echo "$*" >&2; exit 1; }
spire() { kubectl -n $SPIRE_NS exec spire-server-0 -c spire-server -- spire-server "$@"; }
policy_check() {
  if kubectl -n $NS get cnp db-only-from-web >/dev/null 2>&1; then
    die "The Cilium policy is on, so dbstatus can't reach the DB at all. Run ./07-policy.sh off first."
  fi
}

# --- probes, run from web-client (app=web, always allowed by the Cilium policy)
# "|| true" because psql exits non-zero here on purpose, and pipefail would hide the match.
cert_login_on() { # TLS without a client certificate: with cert login on, the server says so by name
  local out; out=$(kubectl -n $NS exec web-client -- psql "host=db user=app dbname=appdb sslmode=require connect_timeout=3" -tAc 'select 1' 2>&1 || true)
  case $out in *"valid client certificate"*) return 0 ;; *) return 1 ;; esac
}
password_plain() { kubectl -n $NS exec web-client -- env PGPASSWORD=apppass psql "host=db user=app dbname=appdb sslmode=disable connect_timeout=3" -tAc 'select 1' 2>&1 || true; }
in_mode() { # mixed | strict | off
  local pw; pw=$(password_plain)
  case $1 in
    mixed)  [ "$pw" = 1 ] && cert_login_on ;;
    strict) case $pw in *"no pg_hba.conf entry"*) cert_login_on ;; *) return 1 ;; esac ;;
    off)    [ "$pw" = 1 ] && ! cert_login_on ;;
  esac
}

make_ca() {
  [ -f $CA_DIR/node.crt ] && return
  echo "== enrollment CA and a certificate for dbvm's agent ($CA_DIR/)"
  mkdir -p $CA_DIR; chmod 700 $CA_DIR
  cat >$CA_DIR/ext.cnf <<'C'
[req]
distinguished_name = dn
[dn]
[ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
[node]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = clientAuth
C
  ( cd $CA_DIR; umask 077
    openssl ecparam -name prime256v1 -genkey -noout -out ca.key
    openssl req -x509 -new -key ca.key -sha256 -days 3650 -subj "/CN=kubelab VM enrollment CA" -config ext.cnf -extensions ca -out ca.crt
    openssl ecparam -name prime256v1 -genkey -noout -out node.key
    openssl req -new -key node.key -subj "/CN=dbvm" -config ext.cnf -out node.csr
    openssl x509 -req -in node.csr -CA ca.crt -CAkey ca.key -CAcreateserial -sha256 -days 825 -extfile ext.cnf -extensions node -out node.crt )
}

# (Re)build the Secret that becomes dbvm's "spiffe" disk. $1 = mode
vm_secret() {
  local bundle; bundle=$(mktemp)
  kubectl -n $SPIRE_NS get cm spire-bundle -o jsonpath='{.data.bundle\.spiffe}' >"$bundle"
  [ -s "$bundle" ] || die "SPIRE has not published its trust bundle yet. Did ./12-spire.sh install finish?"
  # Module 14 adds a key named "vault". Keep it, or PostgreSQL would lock Vault out.
  local vault keep=(); vault=$(kubectl -n $NS get secret dbvm-spiffe -o go-template='{{with .data.vault}}{{. | base64decode}}{{end}}' 2>/dev/null || true)
  [ -z "$vault" ] || keep=(--from-literal=vault="$vault")
  kubectl -n $NS create secret generic dbvm-spiffe --dry-run=client -o yaml \
    --from-literal=mode="$1" --from-file=bundle.spiffe="$bundle" \
    --from-file=spire/guest-setup.sh --from-file=spire/agent.conf \
    --from-file=spire/helper-vm.conf --from-file=spire/versions \
    --from-file=$CA_DIR/node.crt --from-file=$CA_DIR/node.key \
    ${keep[@]+"${keep[@]}"} | kubectl apply -f -
  rm -f "$bundle"
}

restart_vm() {
  local old; old=$(kubectl -n $NS get vmi dbvm -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
  if [ -n "$old" ]; then
    echo "== restarting dbvm"
    virtctl -n $NS restart dbvm
    for i in $(seq 1 60); do
      new=$(kubectl -n $NS get vmi dbvm -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
      [ -n "$new" ] && [ "$new" != "$old" ] && break
      [ "$i" = 60 ] && die "dbvm did not restart within 3 minutes. Look at: kubectl -n $NS get vm,vmi,pods"
      sleep 3
    done
  else
    virtctl -n $NS start dbvm
    kubectl -n $NS wait vmi/dbvm --for=create --timeout=2m >/dev/null
  fi
  kubectl -n $NS wait vmi/dbvm --for=condition=Ready --timeout=10m >/dev/null
}

wait_mode() {
  printf '   waiting for the guest setup, mode=%s (1-5 min)' "$1"
  for i in $(seq 1 90); do
    in_mode "$1" && { echo ' done'; return; }
    sleep 5; printf '.'
  done
  echo
  die "The guest never reached mode=$1. Look inside: virtctl -n $NS console dbvm (ubuntu/ubuntu), then
  sudo journalctl -u spiffe-setup -u spire-agent -u spiffe-helper --no-pager | tail -40"
}

set_mode() {
  kubectl -n $NS get secret dbvm-spiffe >/dev/null 2>&1 || die "Run ./12-spire.sh vm first."
  make_ca; vm_secret "$1"; restart_vm; wait_mode "$1"
}

case "${1:-}" in
install)
  kubectl get storageclass local-path >/dev/null 2>&1 || die "No local-path StorageClass. Run ./08-cdi.sh install first."
  command -v helm >/dev/null || brew install helm
  make_ca
  echo "== SPIRE CRDs $CRDS_VERSION and chart $CHART_VERSION"
  helm upgrade --install spire-crds spire-crds --repo $CHART_REPO --version $CRDS_VERSION \
    -n $SPIRE_NS --create-namespace
  helm upgrade --install spire spire --repo $CHART_REPO --version $CHART_VERSION \
    -n $SPIRE_NS -f spire/values.yaml \
    --set-file spire-server.nodeAttestor.x509POP.caBundle.bundle=$CA_DIR/ca.crt
  kubectl -n $SPIRE_NS rollout status statefulset/spire-server --timeout=10m
  kubectl -n $SPIRE_NS rollout status daemonset/spire-agent --timeout=10m
  kubectl -n $SPIRE_NS rollout status daemonset/spire-spiffe-csi-driver --timeout=5m
  echo "== identities"
  # The controller manager's webhook can need a few seconds after the pod is ready
  for i in $(seq 1 20); do
    kubectl apply -f demo/60-spiffe-ids.yaml && break
    [ "$i" = 20 ] && exit 1
    sleep 3
  done
  kubectl -n $SPIRE_NS get pods -o wide
  echo; echo "Next: ./12-spire.sh vm" ;;

vm)
  [ -n "$(kubectl -n $NS get vm dbvm -o jsonpath='{.spec.dataVolumeTemplates}' 2>/dev/null)" ] \
    || die "dbvm is not the persistent version. Run ./08-cdi.sh db first."
  for dv in dbvm-root dbvm-pgdata; do
    [ "$(kubectl -n $NS get dv $dv -o jsonpath='{.status.phase}' 2>/dev/null)" = Succeeded ] \
      || die "Disk $dv is not ready. Check: kubectl -n $NS get dv, and re-run ./08-cdi.sh db"
  done
  MODE=$(kubectl -n $NS get secret dbvm-spiffe -o go-template='{{.data.mode | base64decode}}' 2>/dev/null || true)
  [ "$MODE" = strict ] || MODE=mixed      # re-running "vm" keeps a locked DB locked
  make_ca; vm_secret "$MODE"
  kubectl apply -f demo/61-dbvm-spiffe.yaml
  restart_vm; wait_mode "$MODE"
  spire agent list
  echo; echo "Next: ./12-spire.sh app" ;;

app)
  kubectl -n $NS get deploy dbstatus >/dev/null 2>&1 || die "dbstatus is not deployed. Run ./07-policy.sh app first."
  kubectl apply -f demo/63-spiffe-pods.yaml
  kubectl -n $NS patch deploy dbstatus --patch-file demo/62-dbstatus-spiffe-patch.yaml
  kubectl -n $NS rollout status deploy/dbstatus --timeout=5m
  kubectl -n $NS wait pod/stranger --for=condition=Ready --timeout=5m
  echo; echo "Next: ./12-spire.sh test   (live view: ./07-policy.sh app)" ;;

test)
  policy_check
  FAIL=0
  ok()  { echo "   -> PASS: $1"; }
  bad() { echo "   -> FAIL: $1"; FAIL=1; }
  expect() { # description, text that must be in the output, output
    echo "$3" | tail -3 | sed 's/^/      /'
    if echo "$3" | grep -q "$2"; then ok "$1"; else bad "$1"; fi
  }
  echo "== 1) dbstatus logs in with its certificate, no password"
  OUT=$(kubectl -n $NS exec deploy/dbstatus -c app -- python -c '
import os, psycopg
assert "password" not in os.environ["DSN"]
with psycopg.connect(os.environ["DSN"]) as c:
    r = c.execute("select current_user, version, client_dn, client_serial::text from pg_stat_ssl where pid=pg_backend_pid()").fetchone()
    print("db user", r[0], "|", r[1], "| cert", r[2], "| serial", r[3])
    print("note:", c.execute("select body from notes order by id limit 1").fetchone()[0])' 2>&1 || true)
  expect "the DB saw CN=dbstatus.demo and mapped it to app" 'db user app.*CN=dbstatus.demo' "$OUT"
  echo "== 2) intruder knows the password but has no certificate"
  OUT=$(kubectl -n $NS exec intruder -- env PGPASSWORD=apppass psql "host=db user=app dbname=appdb sslmode=require connect_timeout=5" -tAc 'select 1' 2>&1 || true)
  expect "rejected over TLS" 'valid client certificate' "$OUT"
  echo "== 3) stranger has a valid certificate from the same CA, but the DB doesn't know it"
  OUT=$(kubectl -n $NS exec stranger -c psql -- psql "host=db user=app dbname=appdb connect_timeout=5 sslmode=verify-full sslrootcert=/certs/ca.crt sslcert=/certs/tls.crt sslkey=/certs/tls.key" -tAc 'select 1' 2>&1 || true)
  expect "authenticated, but not authorized as app" 'certificate authentication failed for user "app"' "$OUT"
  echo "== 4) the old password over a plain connection"
  OUT=$(password_plain)
  if [ "$OUT" = 1 ]; then
    echo "   -> STILL WORKS (mixed mode). Close it with: ./12-spire.sh lock"
  else
    expect "the password is useless now" 'no pg_hba.conf entry' "$OUT"
  fi
  exit $FAIL ;;

gui)
  command -v python3 >/dev/null || die "python3 is missing. Install it with: brew install python"
  kubectl -n $NS get pod stranger >/dev/null 2>&1 || die "Run ./12-spire.sh app first."
  exec python3 spire/gui.py ;;

lock)
  # Don't lock everyone out: dbstatus must already be on certificates
  case $(kubectl -n $NS get deploy dbstatus -o jsonpath='{.spec.template.spec.containers[0].env}' 2>/dev/null) in
    *sslcert=*) ;;
    *) die "dbstatus still uses the password. Run ./12-spire.sh app first." ;;
  esac
  set_mode strict
  echo; echo "Adminer, web-client and ./08-cdi.sh test use the password, so they stop working until ./12-spire.sh unlock."
  echo "Next: ./12-spire.sh test" ;;

unlock) set_mode mixed ;;

refresh)  # used by ./14-vault.sh: same mode, new contents on the spiffe disk
  [ -f $CA_DIR/node.crt ] || die "$CA_DIR/ is missing. Run this in the folder where you ran ./12-spire.sh install."
  set_mode "$(kubectl -n $NS get secret dbvm-spiffe -o go-template='{{.data.mode | base64decode}}')" ;;

status)
  echo "== agents (one on the worker, one inside dbvm)"; spire agent list
  echo "== entries";  spire entry show
  echo "== dbstatus certificate"
  kubectl -n $NS exec deploy/dbstatus -c app -- python -c '
import ssl; c = ssl._ssl._test_decode_cert("/certs/tls.crt")
print("  ID     ", [v for k, v in c["subjectAltName"] if k == "URI"][0]); print("  serial ", c["serialNumber"]); print("  expires", c["notAfter"])' \
    || echo "  none yet (run ./12-spire.sh app)" ;;

uninstall)
  if kubectl -n $NS get secret dbvm-spiffe >/dev/null 2>&1; then
    set_mode off
    kubectl apply -f demo/50-dbvm-persistent.yaml
    restart_vm
    kubectl -n $NS delete secret dbvm-spiffe
  fi
  if kubectl -n $NS get deploy dbstatus >/dev/null 2>&1; then
    kubectl -n $NS delete deploy dbstatus
    kubectl apply -f demo/40-dbstatus-app.yaml
  fi
  kubectl delete -f demo/63-spiffe-pods.yaml -f demo/60-spiffe-ids.yaml --ignore-not-found
  helm -n $SPIRE_NS uninstall spire
  helm -n $SPIRE_NS uninstall spire-crds
  kubectl delete ns $SPIRE_NS
  echo "Kept $CA_DIR/ (delete it by hand if you want a new enrollment CA)." ;;

*) sed -n '2,13p' "$0"; exit 1 ;;
esac
