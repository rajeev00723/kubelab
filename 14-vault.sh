#!/usr/bin/env bash
# Module 14: Vault. Workloads prove who they are with SPIRE and get a short-lived DB user back.
#   ./14-vault.sh install    Vault, and logins with SPIRE identities
#   ./14-vault.sh db         let Vault create users in PostgreSQL (restarts dbvm once)
#   ./14-vault.sh app        two demo workloads: report and visitor
#   ./14-vault.sh test       who gets a secret, who doesn't, and what revoking does
#   ./14-vault.sh creds      a read-only DB user for you, valid for 1 hour (works in Adminer)
#   ./14-vault.sh open       open Vault's web page (Ctrl+C stops)
#   ./14-vault.sh unseal     needed after every restart of the lab or of the Vault pod
#   ./14-vault.sh status     Vault, and the DB users it has handed out
#   ./14-vault.sh uninstall  remove Vault and its DB users. dbvm and dbstatus keep running
# Needs module 12 (SPIRE, dbvm and dbstatus on certificates).
# .vault-keys/ holds Vault's unseal key and root token. Lose it and Vault stays locked.
set -euo pipefail
cd "$(dirname "$0")"
export KUBECONFIG=${KUBECONFIG:-~/.kube/config-kubevirt-lab}
export HOMEBREW_NO_AUTO_UPDATE=1
NS=demo
VNS=vault
CHART_VERSION=0.35.0        # the image version, Vault 2.2.3, is in vault/values.yaml
CHART_REPO=${CHART_REPO:-https://helm.releases.hashicorp.com}
KEYS=.vault-keys            # in .gitignore
UI_PORT=${UI_PORT:-8098}
REPORT_ID=spiffe://kubelab.local/ns/demo/sa/report

die() { echo "$*" >&2; exit 1; }
quiet() { local out; out=$("$@" 2>&1) || { echo "$out" >&2; return 1; }; }
wait_for() { # $1 seconds, then a command that must succeed
  local end=$((SECONDS + $1)); shift
  until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 3; done
}
field() { # $1 = name. Reads Vault's JSON from stdin, prints the first value (or list item) of that name
  { tr -d ' \n'; echo; } | sed -n "s/.*\"$1\":\[*\"\([^\"]*\)\".*/\1/p"
}
# Run the vault command in the pod as admin. The token goes in through stdin, so it never
# shows up in a process list. Input for the command itself, if any, follows it.
v_in() { { field root_token <$KEYS/init.json; cat; } | kubectl -n $VNS exec -i vault-0 -c vault -- \
  sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; exec vault "$@"' vault "$@"; }
v() { v_in "$@" </dev/null; }

seal_status() { # sealed | unsealed | new | down
  local s; s=$(kubectl -n $VNS exec vault-0 -c vault -- vault status -format=json 2>/dev/null | tr -d ' \n' || true)
  case $s in
    *'"initialized":false'*) echo new ;;
    *'"sealed":true'*) echo sealed ;;
    *'"sealed":false'*) echo unsealed ;;
    *) echo down ;;
  esac
}
is_up() { [ "$(seal_status)" != down ]; }
unseal() {
  wait_for 240 is_up || { kubectl -n $VNS get pods; kubectl -n $VNS get events --field-selector type=Warning | tail -5; die "Vault does not answer."; }
  case $(seal_status) in
    new) die "Vault is empty. Run ./14-vault.sh install first." ;;
    sealed)
      [ -s $KEYS/init.json ] || die "Vault is sealed and $KEYS/init.json is not in this folder. Run this where you ran install."
      printf '{"key":"%s"}' "$(field unseal_keys_b64 <$KEYS/init.json)" \
        | quiet kubectl -n $VNS exec -i vault-0 -c vault -- vault write sys/unseal -
      echo "   Vault is unsealed" ;;
  esac
  quiet kubectl -n $VNS wait pod/vault-0 --for=condition=Ready --timeout=90s
}
need_vault() {
  kubectl -n $VNS get pod vault-0 >/dev/null 2>&1 || die "Run ./14-vault.sh install first."
  unseal
  [ -s $KEYS/init.json ] || die "$KEYS/init.json is not in this folder. Run this where you ran install."
}
policy_check() {
  if kubectl -n $NS get cnp db-only-from-web >/dev/null 2>&1; then
    die "The Cilium policy is on, so Vault and report can't reach the DB at all. Run ./07-policy.sh off first."
  fi
}
db_linked() { v read database/creds/human >/dev/null 2>&1; }
vault_key() { # what the guest finds in the file "vault" on its spiffe disk
  kubectl -n $NS patch secret dbvm-spiffe --type merge -p "{\"stringData\":{\"vault\":\"$1\"}}" >/dev/null
}
psql_as() { # user password sql, from web-client, over TLS
  kubectl -n $NS exec web-client -- env PGPASSWORD="$2" psql "host=db user=$1 dbname=appdb sslmode=require connect_timeout=5" -tAc "$3" 2>&1 || true
}

case "${1:-}" in
install)
  kubectl get csidriver csi.spiffe.io >/dev/null 2>&1 || die "SPIRE is not installed. Run module 12 first (./12-spire.sh install)."
  command -v helm >/dev/null || brew install helm
  echo "== identities for Vault and its clients"
  kubectl create ns $VNS --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -f demo/70-vault-ids.yaml -f vault/sidecars.yaml
  echo "== Vault, chart $CHART_VERSION"
  # From another folder on purpose: helm would take our own folder vault/ for the chart
  ( LAB=$PWD; cd /
    helm upgrade --install vault vault --repo "$CHART_REPO" --version $CHART_VERSION \
      -n $VNS -f "$LAB/vault/values.yaml" --hide-notes )
  echo "== waiting for Vault to start (1-4 min the first time)"
  wait_for 300 is_up || { kubectl -n $VNS describe pod vault-0 | tail -15; die "Vault did not start."; }

  if [ "$(seal_status)" = new ]; then
    echo "== first start: creating the unseal key and root token in $KEYS/"
    ( umask 077; mkdir -p $KEYS
      [ ! -s $KEYS/init.json ] || mv $KEYS/init.json "$KEYS/init.json.old-$(date +%s)"
      kubectl -n $VNS exec vault-0 -c vault -- vault operator init -key-shares=1 -key-threshold=1 -format=json >$KEYS/init.json )
    [ -n "$(field root_token <$KEYS/init.json)" ] || die "Vault did not return its keys. Run ./14-vault.sh uninstall, then install again."
  fi
  unseal

  echo "== audit log, stored secrets, and logins with SPIRE identities"
  has() { v "$1" list -format=json | grep -q "\"$2/\""; }     # $1 = audit | secrets | auth
  has audit file    || quiet v audit enable file file_path=stdout
  has secrets kv    || quiet v secrets enable -path=kv -version=2 kv
  v kv get kv/demo/report >/dev/null 2>&1 || quiet v kv put kv/demo/report api_token="demo-$(openssl rand -hex 8)"
  quiet v_in policy write report - <vault/report-policy.hcl
  has auth spire    || quiet v auth enable -path=spire jwt
  # Vault asks the helper in its own pod for SPIRE's public keys, so nothing here expires
  wait_for 60 quiet v write auth/spire/config jwks_url=http://127.0.0.1:8083/keys jwt_supported_algs=RS256,ES256 \
    || die "Vault can't read SPIRE's public keys. Look at: kubectl -n $VNS logs vault-0 -c spire-keys"
  # The one line that matters: this SPIFFE ID gets this policy
  quiet v write auth/spire/role/report role_type=jwt user_claim=sub bound_audiences=vault \
    bound_subject=$REPORT_ID token_policies=report token_ttl=1h
  kubectl -n $VNS get pods -o wide
  echo; echo "Next: ./14-vault.sh db   (restarts dbvm, the database is away for 1-5 min)" ;;

db)
  need_vault; policy_check
  kubectl -n $NS get secret dbvm-spiffe >/dev/null 2>&1 || die "dbvm has no SPIFFE disk. Run ./12-spire.sh vm and app first."
  if db_linked; then echo "Vault already creates users in PostgreSQL. Next: ./14-vault.sh app"; exit; fi
  has_db() { v secrets list -format=json | grep -q '"database/"'; }
  has_db || quiet v secrets enable database

  echo "== the guest creates the role vault_admin, with a random first password"
  FIRST=$(openssl rand -hex 24)
  vault_key "$FIRST"
  ./12-spire.sh refresh
  echo "== connecting Vault to PostgreSQL"
  # verify-full: Vault checks that it really talks to dbvm, against SPIRE's CA
  connect() {
    printf '{"plugin_name":"postgresql-database-plugin","allowed_roles":"report,human","username":"vault_admin","password":"%s","password_authentication":"scram-sha-256","connection_url":"postgresql://{{username}}:{{password}}@db.demo.svc:5432/appdb?sslmode=verify-full&sslrootcert=/svid/ca.crt&connect_timeout=5"}' "$FIRST" \
      | v_in write database/config/appdb - 2>&1
  }
  for i in $(seq 1 40); do
    OUT=$(connect) && break
    [ "$i" = 40 ] && die "Vault can't log in to PostgreSQL: $OUT"
    sleep 3
  done
  echo "== Vault replaces that password. From now on nobody but Vault knows it"
  quiet v write -f database/rotate-root/appdb
  vault_key keep
  SQL="CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}' IN ROLE vault_readonly;"
  DROP="SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '{{name}}'; DROP ROLE IF EXISTS \"{{name}}\";"
  quiet v write database/roles/report db_name=appdb creation_statements="$SQL" revocation_statements="$DROP" default_ttl=5m max_ttl=15m
  quiet v write database/roles/human  db_name=appdb creation_statements="$SQL" revocation_statements="$DROP" default_ttl=1h max_ttl=1h
  db_linked || die "Vault is connected but can't create a user. Try: ./14-vault.sh creds"
  echo; echo "Next: ./14-vault.sh app" ;;

app)
  need_vault; policy_check
  db_linked || die "Run ./14-vault.sh db first."
  kubectl apply -f demo/71-vault-apps.yaml
  kubectl -n $NS rollout status deploy/report --timeout=5m
  kubectl -n $NS wait pod/visitor --for=condition=Ready --timeout=5m
  echo; echo "Next: ./14-vault.sh test   (live: kubectl -n demo logs deploy/report -c app -f)" ;;

test)
  need_vault; policy_check
  FAIL=0
  ok()  { echo "   -> PASS: $1"; }
  bad() { echo "   -> FAIL: $1"; FAIL=1; }
  expect() { # description, text that must be in the output, output
    echo "$3" | tail -3 | sed 's/^/      /'
    if echo "$3" | grep -q "$2"; then ok "$1"; else bad "$1"; fi
  }
  as_report() { kubectl -n $NS exec deploy/report -c app -- psql service=db -tAc "$1" 2>&1 || true; }

  echo "== 1) report has no password anywhere, only its SPIRE identity"
  OUT=$(as_report "select 'db user ' || current_user || ' | valid until ' || rolvaliduntil::timestamptz(0) || ' | notes ' || (select count(*) from notes) from pg_roles where rolname = current_user")
  expect "Vault gave it a DB user of its own, and it can read" 'db user v-.* | notes [0-9]' "$OUT"
  echo "== 2) report tries to write"
  expect "its DB user can only read" 'permission denied for table notes' "$(as_report "insert into notes(body) values ('x')")"
  echo "== 3) visitor has a genuine identity, but no role in Vault"
  OUT=$(kubectl -n $NS exec visitor -c vault -- vault write auth/spire/login role=report jwt=@/svid/vault.jwt 2>&1 || true)
  expect "Vault checked the identity and refused it" 'invalid subject' "$OUT"
  echo "== 4) take a DB user back before it expires"
  JSON=$(v read -format=json database/creds/human)
  U=$(echo "$JSON" | field username); P=$(echo "$JSON" | field password); L=$(echo "$JSON" | field lease_id)
  expect "new user $U can log in" '^1$' "$(psql_as "$U" "$P" 'select 1')"
  quiet v lease revoke -sync "$L"      # -sync: wait until PostgreSQL has dropped the user
  expect "after the revoke it can't, the user is gone" 'no pg_hba.conf entry' "$(psql_as "$U" "$P" 'select 1')"
  echo "== 5) report reads the stored secret, and Vault's audit log knows who asked"
  kubectl -n $NS exec deploy/report -c vault-agent -- sh -c '
    export HOME=/tmp VAULT_ADDR=https://vault.vault.svc:8200 VAULT_CACERT=/svid/ca.crt
    VAULT_TOKEN=$(vault write -field=token auth/spire/login role=report jwt=@/svid/vault.jwt) vault kv get kv/demo/report' >/dev/null || true
  OUT=$(kubectl -n $VNS logs vault-0 -c vault --since=2m | grep '"path":"kv/data/demo/report"' | grep -o "\"display_name\":\"[^\"]*\"" | tail -1 || true)
  expect "it names the SPIFFE ID" "$REPORT_ID" "$OUT"
  echo "== 6) dbstatus still uses its certificate"
  OUT=$(kubectl -n $NS exec deploy/dbstatus -c app -- python -c '
import os, psycopg
with psycopg.connect(os.environ["DSN"]) as c:
    print(*c.execute("select current_user, client_dn from pg_stat_ssl where pid=pg_backend_pid()").fetchone())' 2>&1 || true)
  expect "nothing changed for it" 'app .*CN=dbstatus.demo' "$OUT"
  exit $FAIL ;;

creds)
  need_vault
  JSON=$(v read -format=json database/creds/human) || die "Run ./14-vault.sh db first."
  cat <<MSG

  System    PostgreSQL
  Server    db
  Username  $(echo "$JSON" | field username)
  Password  $(echo "$JSON" | field password)
  Database  appdb

Read-only, and gone in 1 hour. Adminer: ./06-gui.sh open
MSG
  ;;

open)
  need_vault
  kubectl -n $VNS port-forward pod/vault-0 "$UI_PORT:8202" >/dev/null & PF=$!
  trap 'kill $PF 2>/dev/null' EXIT
  sleep 2
  cat <<MSG

  Vault  http://localhost:$UI_PORT   method Token, token $(field root_token <$KEYS/init.json)

This is the root token, which may do everything. Ctrl+C stops.
MSG
  command -v open >/dev/null && open "http://localhost:$UI_PORT"
  wait ;;

unseal) need_vault; echo "Vault is ready" ;;

status)
  kubectl -n $VNS get pods
  STATE=$(seal_status); echo "Vault: $STATE"
  [ "$STATE" = unsealed ] || die "Run ./14-vault.sh unseal"
  for r in report human; do
    echo "== DB users handed out for the role $r"
    v list "sys/leases/lookup/database/creds/$r" 2>/dev/null | sed '1,2d; s/^/   /' || true
  done
  kubectl -n $NS get pods -l vault-client=true ;;

uninstall)
  if [ -s $KEYS/init.json ] && kubectl -n $VNS get pod vault-0 >/dev/null 2>&1; then
    unseal
    echo "== removing the DB users Vault created"
    kubectl delete -f demo/71-vault-apps.yaml --ignore-not-found
    v lease revoke -prefix -sync database/creds \
      || echo "!! Some DB users could not be removed (is dbvm down, or the Cilium policy on?). They can't log in after 1 hour at most."
  fi
  kubectl delete -f demo/71-vault-apps.yaml -f demo/70-vault-ids.yaml --ignore-not-found
  helm -n $VNS uninstall vault --ignore-not-found
  kubectl delete ns $VNS --ignore-not-found      # includes Vault's disk
  [ ! -f $KEYS/init.json ] || mv $KEYS/init.json "$KEYS/init.json.old-$(date +%s)"
  if kubectl -n $NS get secret dbvm-spiffe >/dev/null 2>&1; then
    kubectl -n $NS patch secret dbvm-spiffe --type merge -p '{"data":{"vault":null}}' >/dev/null
    echo "PostgreSQL drops its login rule for Vault at dbvm's next restart. Until then it is unused: nobody has the password."
  fi ;;

*) sed -n '2,13p' "$0"; exit 1 ;;
esac
