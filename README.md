# kubelab: a KubeVirt lab on a MacBook

A two-node Kubernetes cluster on one Mac that runs virtual machines next to containers, with the tools a
real platform needs around it: network policy, storage, monitoring, workload identity, GitOps, secrets,
policy checks and configuration management. You build it one script at a time, and each learning module has
a lesson and most have a `test` command that proves it works.

![The lab in 3D: the Mac, the two Lima VMs, and every pod and VM in its namespace](diagram/lab.png)

[`diagram/index.html`](diagram/index.html) is the interactive version. Open the file in a browser, click any block to read
what it does, or step through nine flows such as "Create a VM" and "Certificate login".

**Contents:** [What you get](#what-you-get) · [Requirements](#requirements) · [Build the lab](#build-the-lab) ·
[Learning modules](#learning-modules) · [Day to day](#day-to-day) · [Web pages and logins](#web-pages-and-logins) ·
[Good to know](#good-to-know) · [Troubleshooting](#troubleshooting) · [Versions](#versions) ·
[Files](#files) · [Remove things](#remove-things) · [Status](#status)

## What you get

| Layer | What runs there |
|---|---|
| **Mac** | Lima, `kubectl`, `virtctl`, `helm`, Ansible. The Kubernetes API is forwarded to `127.0.0.1:6443` |
| **Two Lima VMs** (Ubuntu 24.04) | `master` is the control plane. `worker` runs the workloads and all KubeVirt VMs |
| **Kubernetes** | kubeadm and containerd, with Cilium as the network. Cilium replaces kube-proxy |
| **KubeVirt** | Runs VMs as Kubernetes objects. Both Lima VMs have `/dev/kvm` through nested virtualization |
| **Platform** | Hubble, CDI, Prometheus, Grafana, SPIRE, Argo CD, Vault, Kyverno |

The nodes talk to each other over Lima's `user-v2` network (`192.168.104.0/24`, names `lima-<name>.internal`).

### The virtual machines

| VM | Namespace | Size | Created by | Its job |
|---|---|---|---|---|
| `testvm` | `default` | 1 CPU, 1 GiB | `03-install-kubevirt.sh` | First test VM. Also used to try an alert |
| `dbvm` | `demo` | 2 CPUs, 1 GiB | `04-demo.sh`, then modules 08 and 12 | PostgreSQL 16 on persistent disks (10 GiB system, 5 GiB data) |
| `gitvm` | `vms` | 1 CPU, 1 GiB | Argo CD, from `gitops/vms/` | Shows that a VM can come from Git |
| `web1`, `web2` | `fleet` | 1 CPU, 768 MiB each | Ansible | Two nginx servers behind one Service |

Only `dbvm` keeps its data. The others boot from a containerDisk, so they start fresh after every restart.

### The demo pods in `demo`

| Pod | What it is for |
|---|---|
| `web` | Adminer, a web page for the database. Labelled `app=web`, so the network policy lets it through |
| `web-client` | A shell with `psql`, also `app=web`. The scripts test from here |
| `intruder` | A pod that must not reach the database |
| `dbstatus` | Live page that shows whether it can reach the database. Logs in with a certificate after module 12 |
| `stranger` | Has a genuine SPIRE certificate, but no right to the database |
| `report` | Gets a database user from Vault that lives for minutes |
| `visitor` | Has a genuine SPIRE identity, but no role in Vault |

## Requirements

- Apple Silicon **M3 or newer** with **macOS 15 or newer**. Nested virtualization needs both.
- [Homebrew](https://brew.sh). The scripts install what is missing: Lima, `kubectl`, `cilium-cli`, `hubble`, `helm`, `k9s`, Headlamp and `uv`.
- **Memory:** the two nodes may use 17 GiB together. The lab was built on a MacBook Pro with 24 GiB, which is
  enough if you quit big apps first.
- **Disk:** each node has a virtual disk of up to 40 GiB.
- An internet connection. Images, charts and packages are downloaded during the installs.

## Build the lab

```bash
git clone https://github.com/rajeev00723/kubelab.git
cd kubelab
chmod +x *.sh
```

Look at `config.env` before you start. It sets the size of the nodes and the versions:

| Setting | Default | |
|---|---|---|
| `MASTER_CPUS`, `MASTER_MEMORY` | 4, 5 GiB | |
| `WORKER_CPUS`, `WORKER_MEMORY` | 6, 12 GiB | KubeVirt VMs run here |
| `DISK` | 40 GiB | For each node |
| `K8S_MINOR` | `v1.36` | Check which Kubernetes versions KubeVirt supports before you raise it |
| `POD_CIDR` | `10.244.0.0/16` | |
| `CNI` | `cilium` | `flannel` also works for the basics, but steps 04, 05 and 07 need Cilium |
| `CILIUM_VERSION` | `v1.20.5` | |

Then run these in order:

```bash
./01-create-vms.sh            # the two Lima VMs, and a check for /dev/kvm
./02-install-kubernetes.sh    # Kubernetes, Cilium, and ~/.kube/config-kubevirt-lab
export KUBECONFIG=~/.kube/config-kubevirt-lab
./03-install-kubevirt.sh      # KubeVirt, virtctl, and the VM testvm
./04-demo.sh                  # PostgreSQL in a VM, app pods, and Cilium policies
```

The scripts find the kubeconfig by themselves. The `export` is for your own `kubectl` and `virtctl` commands, so
repeat it in every new terminal tab.

`04-demo.sh` tests the database before and after the policy. Afterwards only `app=web` can reach it, and Cilium
refuses an HTTP `DELETE` on the web page.

### See it

| Script | What it does |
|---|---|
| `./05-hubble.sh` | Turns on Hubble and streams the network flows of the demo |
| `./06-gui.sh install`, then `open` | Headlamp, k9s, the Hubble traffic map and Adminer. Run `05-hubble.sh` first |
| `./07-policy.sh app` | Opens `dbstatus`, a live map of the path from the app to the database VM |
| `./07-policy.sh on\|off\|allow\|status` | Switches the database policy: on, off, or on with `dbstatus` allowed |

A command that opens a page keeps running. Use another tab for the next command, and stop it with Ctrl+C.

## Learning modules

Each module is one script and one lesson. The lesson explains the parts, what to try, and what can go wrong.
Run the subcommands in the order shown. A script without a subcommand, or with an unknown one, prints its help.

| Module | You learn | Run | Needs |
|---|---|---|---|
| **08 [CDI](lessons/08-cdi.md)** | Persistent disks for VMs. A row in the database survives a restart | `./08-cdi.sh install`, `db`, `test` | Step 04 |
| **11 [Monitoring](lessons/11-monitoring.md)** | Prometheus and Grafana for nodes and VMs, a lab dashboard, two VM alerts | `./11-monitoring.sh install`, `test`, `open` | 08 |
| **12 [SPIRE](lessons/12-spire.md)** | Workloads log in to PostgreSQL with one-hour certificates instead of a password | `./12-spire.sh install`, `vm`, `app`, `test`, `lock`, `test` | 08, `07-policy.sh app` |
| **13 [Argo CD](lessons/13-argocd.md)** | VMs are created, changed and repaired from this repo | `./13-argocd.sh install`, `test`, `open` | Step 04 |
| **14 [Vault](lessons/14-vault.md)** | Database users that live for minutes, given out for a SPIRE identity | `./14-vault.sh install`, `db`, `app`, `test` | 12 |
| **15 [Kyverno](lessons/15-kyverno.md)** | Rules for new VMs: CPUs and memory stated, 4 CPUs and 4 GiB at most, an `app` label | `./15-kyverno.sh install`, `report`, `enforce`, `test` | Step 04 |
| **16 [Ansible](lessons/16-ansible.md)** | Creates two VMs, sets up what is inside, and repairs changes made by hand | `./16-ansible.sh install`, `vms`, `setup`, `test` | Step 04 |

Numbers 09 and 10 are reserved for live migration and egress policies, which aren't built yet.

**Before modules 12 and 14, run `./07-policy.sh off`.** `04-demo.sh` leaves the database policy on, and then neither
`dbstatus` nor Vault can reach the database. The `load` test in module 11 needs it off too.

More commands worth knowing:

| Command | What it does |
|---|---|
| `./11-monitoring.sh load` | Keeps the CPUs of `dbvm` busy for 4 minutes, to watch in Grafana |
| `./11-monitoring.sh alert` | Pauses `testvm` until an alert fires, then resumes it |
| `./12-spire.sh gui` | Four pods try to log in to the database every few seconds, live in the browser |
| `./13-argocd.sh dbvm` | Also shows `dbvm` in Argo CD, with manual sync only. Needs module 12 |
| `./14-vault.sh creds` | A read-only database user for you, valid for one hour |
| `./15-kyverno.sh ui`, `ui-off` | Policies and reports in the browser, and removing that page again |
| `./15-kyverno.sh warn` | Policies only warn, instead of refusing |
| `./16-ansible.sh setup --check --diff` | Shows what Ansible would change, without changing it |
| `./16-ansible.sh ssh web1` | Logs in to a VM the way Ansible does |

### How the parts fit together

The database in `dbvm` is guarded in layers, and each module adds one:

1. **Cilium** decides which pods can reach port 5432, by label.
2. **SPIRE** proves who is calling. `dbstatus` logs in with a certificate that renews itself.
3. **Vault** creates a short-lived database user for workloads that only understand a user name and password.
4. **Kyverno** checks every new VM at the Kubernetes API, whoever creates it.

Two tools look after the other VMs. **Argo CD** keeps the VM objects in `vms` equal to Git, all the time.
**Ansible** sets up what is inside the VMs in `fleet`, when you run it.

## Day to day

```bash
./lab.sh stop      # shuts the VMs down cleanly, then the nodes
./lab.sh start     # nodes, KubeVirt, Vault, then the VMs one at a time
./lab.sh status    # memory of the Mac, nodes and VMs
```

Use `./lab.sh stop` before you restart the Mac. `start` unseals Vault for you and says how long each VM took to boot.
If you start the nodes another way, or the Vault pod restarts, run `./14-vault.sh unseal` yourself.

Useful commands:

```bash
kubectl get vm,vmi -A                 # all VMs
virtctl -n demo console dbvm          # console, leave with Ctrl+]
virtctl -n vms restart gitvm          # restart a VM
limactl shell worker                  # a shell on a node
```

To change the size of a node that already exists, stop the lab, run for example `limactl edit --memory 10 --tty=false worker`,
and start the lab again. `config.env` only counts when the VMs are created.

## Web pages and logins

| Page | Address | Open it with | Login |
|---|---|---|---|
| Adminer | http://localhost:8080 | `./06-gui.sh open` | Server `db`, database `appdb`, user `app`, password `apppass`. After `./12-spire.sh lock`, use `./14-vault.sh creds` |
| Hubble UI | http://localhost:12000 | `./06-gui.sh open` | None. Pick the namespace `demo` |
| dbstatus | http://localhost:8090 | `./07-policy.sh app` | None |
| Grafana | http://localhost:3000/d/kubelab | `./11-monitoring.sh open` | `admin`, the script prints the password |
| Prometheus | http://localhost:9090 | `./11-monitoring.sh open` | None |
| SPIRE live test | http://localhost:8095 | `./12-spire.sh gui` | None |
| Argo CD | http://localhost:8096 | `./13-argocd.sh open` | `admin`, the script prints the password |
| `gitvm` page | http://localhost:8097 | `./13-argocd.sh open` | None |
| Vault | http://localhost:8098 | `./14-vault.sh open` | Token, printed by the script |
| Policy Reporter | http://localhost:8099 | `./15-kyverno.sh ui` | None |
| `web1`, `web2` | http://localhost:8101 and 8102 | `./16-ansible.sh open` | None |

Consoles of the VMs: user `ubuntu`, password `ubuntu`.

If a port is taken, choose another one: `GRAFANA_PORT` and `PROM_PORT` (module 11), `GUI_PORT` (12), `UI_PORT` and
`PAGE_PORT` (13), `UI_PORT` (14 and 15), `PORT` (16). For example `UI_PORT=8110 ./15-kyverno.sh ui`.

## Good to know

### Keep these folders safe
The scripts create them in this folder on your Mac. Git ignores them, and they must never be committed.

| Folder or file | What is in it | If you lose it |
|---|---|---|
| `.vault-keys/` | Vault's unseal key and root token | The secrets in Vault are gone |
| `.spire-ca/` | The CA that lets the VM's SPIRE agent join | `dbvm` has to be enrolled again: `./12-spire.sh install`, then `vm` |
| `.ansible/` | Ansible itself and its SSH key | `web1` and `web2` have to be made again |
| `.lab-vms` | Which VMs `lab.sh stop` switched off | Start those VMs by hand |

### What affects what
- **`kubectl delete vm dbvm` deletes the database.** The disks belong to the VM object. `./04-demo.sh clean` deletes the whole
  namespace `demo`, database included. Restarting or stopping the VM is safe.
- **Don't run `./04-demo.sh` again once `dbvm` has persistent disks (module 08).** It puts the first version of `dbvm`, without those disks,
  back in place. `./08-cdi.sh db` then deletes that VM to build the persistent one again, and the old disks go with it. To switch
  the policies, use `./07-policy.sh` instead.
- **`./12-spire.sh lock` turns the password `apppass` off.** Adminer with that password, and `./08-cdi.sh db` and `test`, fail
  until `./12-spire.sh unlock`.
- **Argo CD reads GitHub, not this folder.** A change in `gitops/vms/` counts once it is on `main`. If you use a fork, install with
  `REPO=https://github.com/<you>/kubelab ./13-argocd.sh install`.
- **Argo CD undoes manual changes in `vms`.** To stop `gitvm` for good, set `runStrategy: Halted` in Git.
- **With Kyverno enforcing, a new VM needs** `cpu.cores`, a memory size and an `app` label on its template. VMs that already run are left alone.
- **`./15-kyverno.sh install` puts the policies back to warnings.** Run `enforce` again after it.

### This is a lab, not a production setup
The passwords for the demo database and the VM consoles are in this public repo. There is one control plane node, one Vault server with a
single unseal key, and storage on one node's local disk. Alerts are shown but not sent anywhere. Each lesson says what you would do
differently in a datacenter.

### Handled by the scripts
- Node IPs are found by their `192.168.104.x` address. The master can get `.1`, so the scripts never assume `.1` is a gateway.
- Cilium gets `socketLB.hostNamespaceOnly=true`. Without it, KubeVirt VMs can't reach Services.
- The KubeVirt operator is applied server-side, because its CRD is too large for client-side apply.
- The VMs use an EFI-bootable Ubuntu image. On arm64, the usual CirrOS image drops to the UEFI shell.
- Lima's automatic port forwarding is off, except for `master:6443`, so the two nodes don't clash.
- `dbvm` gets a new MAC address at every restart. A line in its cloud-init keeps the network working.

## Troubleshooting

| What you see | What to do |
|---|---|
| VMs take very long to boot, SSH times out | The Mac is probably out of memory. Check `./lab.sh status`, quit big apps, then `./lab.sh stop` and `start` |
| `permission denied` when you start a script | `chmod +x *.sh` |
| `kubectl` talks to the wrong cluster, or to none | `export KUBECONFIG=~/.kube/config-kubevirt-lab` |
| "The Cilium policy is on" | `./07-policy.sh off` |
| Vault doesn't answer, `report` fails | `./14-vault.sh unseal` |
| `dbvm` gets no certificate after weeks off | `./12-spire.sh vm` |
| `dbvm` is slow after a restart | Wait about 20 minutes. Ubuntu's automatic updates are the likely cause |
| A pod or VM stays Pending | The worker is full. See `kubectl describe node lima-worker`, and stop a VM you don't need |
| A new VM is refused | Kyverno names the rule in the error. Fix the VM, or read about exceptions in [lesson 15](lessons/15-kyverno.md) |
| `gitvm` still shows the old page after a commit | `virtctl -n vms restart gitvm`. A running VM doesn't pick up a new template |

Each lesson has a longer list for its own module.

## Versions

| Part | Version | Set in |
|---|---|---|
| Kubernetes | 1.36 (1.36.8 in the lab) | `config.env` |
| Cilium | 1.20.5 | `config.env` |
| KubeVirt | Latest stable at install (1.10.0 in the lab) | `03-install-kubevirt.sh` |
| CDI | Latest at install (1.67.0 in the lab) | `CDI_VERSION` |
| local-path-provisioner | Latest at install (0.0.39 in the lab) | `LP_VERSION` |
| kube-prometheus-stack | Chart 96.9.5: Prometheus 3.17, Grafana 13.4 | `11-monitoring.sh` |
| SPIRE | Chart 0.31.2: SPIRE 1.16.1 | `12-spire.sh`, `spire/versions` |
| Argo CD | Chart 10.20.14: Argo CD 3.6.7 | `13-argocd.sh` |
| Vault | Chart 0.35.0 with Vault 2.2.3 | `14-vault.sh`, `vault/values.yaml` |
| Kyverno | Chart 3.10.0: Kyverno 1.20.0 | `15-kyverno.sh` |
| Policy Reporter | Chart 3.11.2 | `15-kyverno.sh` |
| Ansible | Package 15.1.0 | `ansible/requirements.txt` |
| Guests | Ubuntu 24.04, PostgreSQL 16 | `demo/`, `gitops/`, `ansible/` |

## Files

| Path | What is in it |
|---|---|
| `01-*.sh` to `07-*.sh` | Build the cluster and the demo |
| `08-*.sh`, `11-*.sh` to `16-*.sh` | One script for each learning module |
| `lab.sh`, `99-teardown.sh` | Stop, start and remove the lab |
| `config.env`, `node-setup.sh` | Settings, and what is installed on each node |
| `testvm.yaml` | The first test VM |
| `lessons/` | One lesson for each module |
| `demo/` | Manifests for `dbvm`, the demo pods, the network policies and the identities |
| `monitoring/`, `spire/`, `vault/`, `policies/` | Settings, dashboard, guest setup and rules for modules 11, 12, 14 and 15 |
| `argocd/`, `gitops/vms/` | The Argo CD applications, and the VMs they create |
| `ansible/` | Inventory, playbooks and roles for module 16 |
| `diagram/` | The 3D diagram |
| `kubelab.zip` | An old copy of the first version (steps 01 to 07). Clone the repo instead |

## Remove things

- **One module:** modules 11 to 16 have `uninstall`. Module 14 needs module 12, so remove 14 first. `./13-argocd.sh uninstall` removes
  `gitvm`, `./16-ansible.sh uninstall` removes `web1` and `web2`, and `./14-vault.sh uninstall` deletes everything stored in Vault.
- **The demo:** `./04-demo.sh clean`, including the database.
- **Everything:** `./99-teardown.sh` deletes both nodes with all their data, and the kubeconfig. It asks nothing and can't be undone. The
  tools from Homebrew and the hidden folders listed above stay on the Mac.

## Status

| Part | State |
|---|---|
| Steps 01 to 07 | Working on the Mac |
| 08 CDI, 11 Monitoring, 12 SPIRE, 13 Argo CD, 14 Vault, 15 Kyverno | Working, all checks passed on the Mac |
| 16 Ansible | Both VMs are set up on the Mac. One complete `test` run without failures is still to come |
| 09 Live migration | Not built. It needs shared storage and a second node that runs VMs |
| 10 Egress policies | Not built |
| Snapshots | Not built. The `local-path` storage doesn't support them |
