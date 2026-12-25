#!/bin/sh
# Runs INSIDE dbvm on every boot, from the read-only "spiffe" disk (Secret dbvm-spiffe).
# Safe to repeat. The Secret's "mode" key decides how PostgreSQL accepts logins:
#   mixed   TLS logins need a SPIFFE certificate; plain logins still take the password
#   strict  certificate only
#   off     undo everything
# Watch it from the Mac:  virtctl -n demo console dbvm   (journalctl -u spiffe-setup)
set -eu
SRC=/run/spiffe-disk
PG=/etc/postgresql/16/main
CERTS=/var/lib/postgresql-spiffe
say() { echo "SPIFFE-SETUP: $*"; }

if [ "${1:-}" = boot ]; then
  # Called from cloud-init bootcmd, too early for network and PostgreSQL.
  # Hand over to a systemd unit that runs once the boot has finished.
  cat >/etc/systemd/system/spiffe-setup.service <<U
[Unit]
Description=Lab SPIFFE setup
After=network-online.target cloud-final.service postgresql.service
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/bin/sh $SRC/guest-setup.sh run
StandardOutput=journal+console
StandardError=journal+console
U
  systemctl daemon-reload
  systemctl start --no-block spiffe-setup.service
  exit 0
fi

MODE=$(cat $SRC/mode)
say "mode=$MODE"

say "waiting for PostgreSQL and the appdb database"
n=0
until sudo -u postgres psql -d appdb -tAc 'select 1 from notes limit 1' >/dev/null 2>&1; do
  n=$((n+1)); [ $n -lt 120 ] || { say "FAILED: PostgreSQL never came up"; exit 1; }
  sleep 5
done
[ -f $PG/pg_hba.conf.pre-spiffe ] || cp -p $PG/pg_hba.conf $PG/pg_hba.conf.pre-spiffe

if [ "$MODE" = off ]; then
  cp -p $PG/pg_hba.conf.pre-spiffe $PG/pg_hba.conf
  rm -f $PG/conf.d/50-spiffe.conf
  systemctl disable --now spiffe-helper spire-agent 2>/dev/null || true
  systemctl reload postgresql
  say "DONE mode=off"; exit 0
fi

# ---- 1. binaries, pinned by version and SHA-256
. $SRC/versions
fetch() { # url sha256 file
  curl -fsSL --retry 10 --retry-all-errors --retry-delay 5 -o "$3" "$1"
  echo "$2  $3" | sha256sum -c --quiet -
}
WANT="$SPIRE_VERSION $HELPER_VERSION"
if [ "$(cat /etc/spire-agent/installed 2>/dev/null)" != "$WANT" ]; then
  case $(uname -m) in
    aarch64) A=arm64; HA=arm64;  SS=$SPIRE_SHA_ARM64; HS=$HELPER_SHA_ARM64 ;;
    x86_64)  A=amd64; HA=x86_64; SS=$SPIRE_SHA_AMD64; HS=$HELPER_SHA_AMD64 ;;
  esac
  say "downloading spire-agent $SPIRE_VERSION and spiffe-helper $HELPER_VERSION"
  T=$(mktemp -d)
  fetch "https://github.com/spiffe/spire/releases/download/v$SPIRE_VERSION/spire-$SPIRE_VERSION-linux-$A-musl.tar.gz" "$SS" $T/spire.tgz
  fetch "https://github.com/spiffe/spiffe-helper/releases/download/v$HELPER_VERSION/spiffe-helper_v${HELPER_VERSION}_Linux-$HA.tar.gz" "$HS" $T/helper.tgz
  tar -xzf $T/spire.tgz -C $T && tar -xzf $T/helper.tgz -C $T
  install -m 755 $T/spire-$SPIRE_VERSION/bin/spire-agent $T/spiffe-helper /usr/local/bin/
  rm -rf $T
  mkdir -p /etc/spire-agent && echo "$WANT" >/etc/spire-agent/installed
fi

# ---- 2. SPIRE agent
install -d -m 700 /etc/spire-agent /var/lib/spire-agent
# New trust bundle or node certificate on the disk: forget the old agent state and attest again.
if ! cmp -s $SRC/bundle.spiffe /etc/spire-agent/bundle.spiffe || ! cmp -s $SRC/node.crt /etc/spire-agent/node.crt; then
  systemctl stop spire-agent 2>/dev/null || true
  rm -rf /var/lib/spire-agent/*
fi
install -m 600 $SRC/agent.conf $SRC/bundle.spiffe $SRC/node.crt $SRC/node.key /etc/spire-agent/
install -d -m 755 /etc/spiffe-helper && install -m 644 $SRC/helper-vm.conf /etc/spiffe-helper/helper.conf
install -d -m 700 -o postgres -g postgres $CERTS

cat >/etc/systemd/system/spire-agent.service <<U
[Unit]
Description=SPIRE agent
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0
[Service]
RuntimeDirectory=spire-agent
RuntimeDirectoryMode=0755
ExecStart=/usr/local/bin/spire-agent run -config /etc/spire-agent/agent.conf
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
U
cat >/etc/systemd/system/spiffe-helper.service <<U
[Unit]
Description=spiffe-helper for PostgreSQL
After=spire-agent.service
StartLimitIntervalSec=0
[Service]
User=postgres
ExecStart=/usr/local/bin/spiffe-helper -config /etc/spiffe-helper/helper.conf
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
U
systemctl daemon-reload
systemctl enable -q spire-agent spiffe-helper
systemctl restart spire-agent spiffe-helper

say "waiting for PostgreSQL's SVID"
n=0
# -checkend: a certificate left over from an earlier boot may have expired
until openssl x509 -in $CERTS/server.crt -noout -checkend 60 >/dev/null 2>&1; do
  n=$((n+1)); [ $n -lt 60 ] || { say "FAILED: no SVID. Agent log:"; journalctl -u spire-agent -n 8 --no-pager -o cat; exit 1; }
  sleep 5
done

# ---- 3. PostgreSQL: serve the SVID, trust the SPIRE CA, map certificate names to DB users
cat >$PG/conf.d/50-spiffe.conf <<C
ssl = on
ssl_cert_file = '$CERTS/server.crt'
ssl_key_file = '$CERTS/server.key'
ssl_ca_file = '$CERTS/ca.crt'
C
# PostgreSQL's cert login compares the certificate's CN, not the SPIFFE ID (a URI SAN).
# SPIRE puts the entry's first DNS name in the CN, so that's the name mapped here.
sed -i '/^spiffe[[:space:]]/d' $PG/pg_ident.conf
echo "spiffe  dbstatus.demo  app" >>$PG/pg_ident.conf
grep -v '^host all all 0.0.0.0/0' $PG/pg_hba.conf.pre-spiffe >/tmp/hba
echo "hostssl appdb app 0.0.0.0/0 cert map=spiffe" >>/tmp/hba
[ "$MODE" = strict ] || echo "hostnossl all all 0.0.0.0/0 scram-sha-256" >>/tmp/hba

# ---- 4. Vault (module 14). The key "vault" holds a first password for vault_admin, or "keep"
# once Vault has replaced that password with one that only Vault knows.
VAULT=$(cat $SRC/vault 2>/dev/null || true)
sql() { sudo -u postgres psql -qX -v ON_ERROR_STOP=1 -d appdb "$@"; }
if [ -n "$VAULT" ]; then
  say "database roles for Vault"
  # vault_readonly: what a Vault-made user may do. vault_admin: may create such users, and
  # nothing else. It can't read the tables or change the users app and postgres.
  sql <<'Q'
SELECT 'CREATE ROLE vault_readonly NOLOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='vault_readonly') \gexec
SELECT 'CREATE ROLE vault_admin' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='vault_admin') \gexec
ALTER ROLE vault_admin LOGIN CREATEROLE;
GRANT vault_readonly TO vault_admin WITH ADMIN TRUE, INHERIT FALSE, SET FALSE;
GRANT pg_signal_backend TO vault_admin;
GRANT USAGE ON SCHEMA public TO vault_readonly;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO vault_readonly;
ALTER DEFAULT PRIVILEGES FOR ROLE app IN SCHEMA public GRANT SELECT ON TABLES TO vault_readonly;
Q
  # Set each first password once. Otherwise every reboot would undo Vault's own password.
  SEEN=/etc/kubelab/vault-password.sha256
  SUM=$(printf %s "$VAULT" | sha256sum)
  if [ "$VAULT" != keep ] && [ "$(cat $SEEN 2>/dev/null)" != "$SUM" ]; then
    printf "ALTER ROLE vault_admin PASSWORD '%s';\n" "$VAULT" | sql    # stdin, so sudo doesn't log it
    mkdir -p /etc/kubelab && echo "$SUM" >$SEEN
  fi
  # Password logins for Vault and its users only, and only over TLS. "+" means "members of".
  echo "hostssl appdb vault_admin,+vault_readonly 0.0.0.0/0 scram-sha-256" >>/tmp/hba
else
  sql -c "DO \$\$ BEGIN IF EXISTS (SELECT FROM pg_roles WHERE rolname='vault_admin') THEN ALTER ROLE vault_admin NOLOGIN; END IF; END \$\$"
fi

cat /tmp/hba >$PG/pg_hba.conf && rm /tmp/hba     # cat keeps owner and mode
systemctl reload postgresql
say "DONE mode=$MODE"
