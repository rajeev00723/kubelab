# Module 12: SPIFFE/SPIRE workload identity

**Goal:** dbstatus logs in to PostgreSQL inside the VM with a certificate that lives for one hour and
renews itself. The password `apppass` stops working.

## Why, when Cilium already protects the DB
Cilium decides **who can reach port 5432**, based on pod labels. Anyone who can create a pod labelled
`app=web` gets through, and then a password in plain YAML opens the database. SPIRE answers a
different question, **who is calling**, with a signed certificate issued only after it has checked the
workload. Keep both: network policy limits reach, identity controls login.

## The pieces
| Piece | What it is | In this lab |
|---|---|---|
| **SPIFFE ID** | A workload's name, as a URI | `spiffe://kubelab.local/ns/demo/sa/dbstatus` |
| **SVID** | The ID inside a short-lived X.509 certificate | 1 hour, renewed at about half its life |
| **Trust domain** | Everything one SPIRE CA vouches for | `kubelab.local` |
| **SPIRE server** | The CA, plus the list of who may have which ID | StatefulSet in `spire-system`, data on `local-path` |
| **SPIRE agent** | Checks workloads on its machine and hands them SVIDs over a Unix socket | A DaemonSet on the worker, and a systemd service inside dbvm |
| **Node attestation** | How an agent proves itself to the server | Nodes: a Kubernetes token (`k8s_psat`). dbvm: a certificate (`x509pop`) |
| **Workload attestation** | How an agent recognises a caller | Pods: asks the kubelet. dbvm: the Unix user (`unix:user:postgres`) |
| **ClusterSPIFFEID / ClusterStaticEntry** | Kubernetes objects that say who gets which ID | `demo/60-spiffe-ids.yaml` |
| **SPIFFE CSI driver** | Mounts the agent's socket into a pod without hostPath | `csi.spiffe.io` volume |
| **spiffe-helper** | Writes the SVID to files for programs that don't speak SPIFFE | Sidecar in dbstatus, systemd service in dbvm |

## Why the VM needs its own agent
The agent on the worker sees a VM as one QEMU process in a virt-launcher pod. It can't tell PostgreSQL
from any other process in the guest. So dbvm runs an agent of its own:

```
dbvm:  postgres --unix socket--> spire-agent --TLS, pod network--> Service spire-server
       ^ "you are uid postgres"  ^ "I hold the key for CN=dbvm"
```

How it gets there: `12-spire.sh vm` creates the Secret `dbvm-spiffe`, and KubeVirt attaches it as a small
read-only disk. cloud-init's `bootcmd` runs on every boot and starts `guest-setup.sh` from that disk.
Your data disks aren't touched.

Red Hat's [proof of concept](https://developers.redhat.com/articles/2026/08/12/extend-zero-trust-workload-identity-manager-with-openshift-virtualization)
does this over VSOCK with a one-time join token. This lab differs in two ways:
- **Plain pod network instead of VSOCK.** The guest can already reach Services, and the agent's connection
  is TLS. That avoids a feature gate and a privileged bridge pod.
- **`x509pop` instead of a join token.** A join token can't be used again, so a VM that was off for longer
  than its agent certificate would be locked out. With `x509pop` it simply attests again.

## Run it
```
./12-spire.sh install   # SPIRE and the identities
./12-spire.sh vm        # agent in dbvm, certificate login (restarts dbvm)
./12-spire.sh app       # dbstatus: certificate instead of password
./12-spire.sh test      # 1-3 pass, 4 says the password still works
./12-spire.sh lock      # certificate only (restarts dbvm)
./12-spire.sh test      # all four pass
```
The Cilium DB policy must be off for `test` (`./07-policy.sh off`), so that you see identity doing the
work and not the network.

## What to observe
1. `./12-spire.sh status`: two agents. The worker's has a `k8s_psat` ID, and dbvm's is `.../x509pop/cn/dbvm`. The master has none, because its taint keeps workloads off it.
2. `test` step 1: PostgreSQL itself reports the client certificate (`pg_stat_ssl`). No password is involved.
3. `test` step 3: `stranger` has a valid certificate from the same CA and is still refused.
   **Authentication** succeeded, **authorization** didn't.
4. Rotation: run `test` now and again after 40 minutes. The serial changes, and nothing restarted.
5. Break it: `kubectl delete clusterspiffeid demo-dbstatus`. dbstatus keeps working until its current
   certificate runs out, an hour at most. Short lifetimes are how SPIRE revokes. Put it back with
   `kubectl apply -f demo/60-spiffe-ids.yaml`.
6. In the VM (`virtctl -n demo console dbvm`, ubuntu/ubuntu):
   `sudo openssl x509 -in /var/lib/postgresql-spiffe/server.crt -noout -subject -dates -ext subjectAltName`

## See it live

`./12-spire.sh gui` opens http://localhost:8095. Every few seconds the page makes a real login attempt from four pods (dbstatus, stranger, intruder, web-client) and shows how far each one got: the network, the proof, the list of names. It also shows each pod's real certificate with a countdown. The buttons run `07-policy.sh` and `12-spire.sh lock` or `unlock` for you.

- Switch the policy to On: three pods stop at the first gate, because Cilium drops the packets before PostgreSQL sees them.
- Switch it Off again: stranger is stopped by PostgreSQL itself, with a genuine certificate.
- Set the password login to Allowed (restarts dbvm): the intruder gets in. Lock it again afterwards.
- Leave it open: the serial number changes by itself when SPIRE renews a certificate.

The page only listens on your Mac and stops with Ctrl+C.

## How PostgreSQL uses it
PostgreSQL doesn't understand SPIFFE IDs. Its `cert` login compares the certificate's **CN**, and SPIRE
fills the CN with the entry's first DNS name. So `dnsNameTemplates: ["dbstatus.demo"]` gives CN
`dbstatus.demo`, and `pg_ident.conf` maps that to the DB user `app`. This means whoever can edit
ClusterSPIFFEIDs decides who gets into the database, so guard that right like an admin right.

dbstatus checks the server too: `sslmode=verify-full` means a fake `db` without a SPIRE certificate
is refused.

## Gotchas
- **After `lock`**, Adminer, web-client and `./08-cdi.sh db|test` fail, because they use the password. `./12-spire.sh unlock` brings it back.
- Re-running `./08-cdi.sh db` removes the spiffe disk from dbvm. Run `./12-spire.sh vm` after it.
- **The lab was off for weeks** and dbvm gets no certificate: run `./12-spire.sh vm` again. It refreshes the trust bundle on the disk. The CA lasts 30 days here (`caTTL`) to make this rare.
- `.spire-ca/` on your Mac holds the enrollment CA's private key. Anyone who has it can enroll a machine as dbvm. Git ignores it.
- **Not for production as is:** the VM's node key sits in a Kubernetes Secret, so anyone who can read Secrets in `demo` can pose as dbvm. On real machines, tie it to hardware with a TPM.
- Don't turn on Cilium's own SPIRE option. Its mutual authentication is deprecated in your version, 1.20, and [removed in 1.21](https://docs.cilium.io/en/latest/operations/upgrade/index.html).

## Undo
`./12-spire.sh uninstall` puts dbvm and dbstatus back on passwords and removes SPIRE. Your data stays.
