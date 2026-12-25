# Module 14: Vault, secrets for a SPIRE identity

**Goal:** a workload shows who it is with SPIRE, and Vault gives it a database user that exists for
minutes. No password in YAML, in a Kubernetes Secret, or in Git.

## Why, when dbstatus already logs in with a certificate
PostgreSQL understands certificates, so dbstatus needs no Vault and stays as it is. But most systems
only accept a user name and password or an API key, and people use tools such as Adminer. Someone has to keep those
secrets, and Vault does it well:
- **Dynamic:** it creates a new DB user for each caller and deletes it afterwards.
- **Stored:** secrets that can't be generated, such as an API key, are kept encrypted and handed out by policy.
- **Recorded:** the audit log says which identity asked for what, and when.

The usual problem is the first secret: a workload needs a password to get its passwords. SPIRE removes it.
**The identity is the login.**

## How report gets into the database
```
report pod ── 1. "who am I?" ─────────────> SPIRE agent     signed statement, valid 5 min, for "vault" only
           ── 2. shows the statement ─────> Vault           checks it with SPIRE's public keys
                                            Vault ── 3. CREATE ROLE v-spire-... ──> PostgreSQL in dbvm
           <─ 4. user + password (5 min, renewed up to 15) ─
           ── 5. ordinary login over TLS ─────────────────> PostgreSQL in dbvm
```
| Piece | Where | Job |
|---|---|---|
| **spiffe-helper** | sidecar in `report` | gets the statement (a JWT-SVID) and SPIRE's CA |
| **vault-agent** | sidecar in `report` | logs in to Vault, writes the DB login to a file in memory, keeps it valid |
| **app** | `report` | reads the file. It doesn't know Vault or SPIRE exist |
| **spiffe-helper** | sidecar in `vault-0` | Vault's own TLS certificate comes from SPIRE and renews itself |
| **spire-keys** | sidecar in `vault-0` | shows Vault the current public keys of SPIRE |

Read `demo/71-vault-apps.yaml` and `vault/values.yaml` next to this table.

## Run it
```
./14-vault.sh install   # Vault, and logins with SPIRE identities
./14-vault.sh db        # restarts dbvm once, the database is away for 1-5 min
./14-vault.sh app       # report and visitor
./14-vault.sh test      # six checks
```
The Cilium DB policy must be off (`./07-policy.sh off`): it only lets `app=web` reach the database.

`db` creates two roles in PostgreSQL. `vault_readonly` may read the tables. `vault_admin` may create and
delete members of `vault_readonly`, but can't read a table or touch the users `app` and `postgres`. Its first
password is replaced by Vault at once, and even you can't read the new one.

## What to try
1. **Watch it change.** `kubectl -n demo logs deploy/report -c app -f`. After at most 15 minutes the user name
   is a different one. Nothing restarted.
2. **Adminer works again.** Module 12's `lock` shut it out. `./14-vault.sh creds` gives you a read-only
   user for one hour. Adminer opens with `./06-gui.sh open`.
3. **Change a stored secret.** `./14-vault.sh open`, then kv > demo/report > new version of `api_token`.
   The log of `report` shows the new last four characters within about a minute.
4. **Be refused.** `kubectl -n demo exec -it visitor -c vault -- sh`, then
   `vault write auth/spire/login role=report jwt=@/svid/vault.jwt`. The identity is genuine, but it is not report.
5. **Take access away.** `./14-vault.sh status` lists the DB users that are out. In the web page,
   Access > Leases can revoke one. It also cuts a session that is open.
6. **Read the audit log.** `kubectl -n vault logs vault-0 -c vault | grep creds/report | tail -1`. The SPIFFE ID
   is there. Secret values are only there as hashes.

## After every restart of the lab
Vault keeps its disk encrypted and starts **sealed**: it runs, but answers nothing until it gets the unseal key.
```
./14-vault.sh unseal
```
Until then `report` fails once its DB user runs out. dbstatus doesn't notice, because it doesn't use Vault.

## Gotchas
- **`.vault-keys/init.json` on your Mac opens everything.** Lose it and the secrets in Vault are gone. Git ignores the folder.
- **dbvm can be slow for about 20 minutes after a restart.** If it ran for days before, it used almost both its CPUs, most likely for
  Ubuntu's automatic updates. Logins then take seconds, and dbstatus, which gives up after 2, shows red now and then. Wait, then run `test` again.
- **Vault's own SPIFFE login is Enterprise only.** This lab runs the free edition, which accepts the same identities through
  its JWT login. With Enterprise you'd use [the SPIFFE auth method](https://developer.hashicorp.com/vault/docs/auth/spiffe).
- **A JWT can be replayed** by whoever steals it, unlike a certificate. That's why it lives five minutes and is only valid for `vault`.
- **`./12-spire.sh lock`, `unlock` and `vm`** keep Vault's access. `./08-cdi.sh db` and `./12-spire.sh uninstall` remove the SPIFFE disk.
  After them run `./12-spire.sh vm`, then `./14-vault.sh db`.
- **SPIRE's CA is renewed within 30 days.** Vault follows by itself. If `report` then complains about an unknown
  authority, restart it: `kubectl -n demo rollout restart deploy/report`.
- **In the datacenter:** three or five Vault servers, unseal key split among several people or automatic unseal with an HSM or KMS,
  root token revoked, audit log sent to another system, and backups with `vault operator raft snapshot save`.

## Undo
`./14-vault.sh uninstall` removes the DB users Vault made, then Vault with everything stored in it. dbvm and dbstatus keep running.
