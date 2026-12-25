# KubeVirt lab on a MacBook (Lima, 2 nodes)

Two Ubuntu 24.04 VMs on Apple Silicon (M3 or newer, macOS 15 or newer):
- `master`: Kubernetes control plane. The API is forwarded to the Mac at 127.0.0.1:6443.
- `worker`: runs workloads and KubeVirt VMs.

Both VMs use Lima `vmType: vz` with `nestedVirtualization: true`, so each has `/dev/kvm`.
They talk to each other over Lima's `user-v2` network (192.168.104.0/24, `lima-<name>.internal`).
The stack is kubeadm, containerd and Cilium 1.20, which replaces kube-proxy and has `socketLB.hostNamespaceOnly=true` set for KubeVirt. Set `CNI=flannel` in `config.env` to use Flannel instead.

## Run (on the Mac, in this folder)
1. Edit `config.env` to set CPU/RAM. Defaults: master 4 CPU/5 GiB, worker 6 CPU/12 GiB.
2. `./01-create-vms.sh`: installs lima and kubectl through Homebrew if missing, creates the VMs, and checks `/dev/kvm`.
3. `./02-install-kubernetes.sh`: installs Kubernetes, runs init and join, installs Cilium (and `cilium-cli` through Homebrew), and writes `~/.kube/config-kubevirt-lab`.
4. `export KUBECONFIG=~/.kube/config-kubevirt-lab`
5. `./03-install-kubevirt.sh`: installs the latest stable KubeVirt and virtctl, then boots `testvm`.

6. `./04-demo.sh`: deploys the demo namespace (a PostgreSQL VM, app pods, Cilium L4 and L7 policies) and tests it before and after the policy.
7. `./05-hubble.sh`: enables Hubble and streams flows for the demo.
8. `./06-gui.sh install`, then `./06-gui.sh open`: sets up Headlamp, k9s and Hubble UI, and opens Adminer.
9. `./07-policy.sh app`: opens a live animated map of the path from the app to the DB VM at http://localhost:8090. `./07-policy.sh on|off|allow` toggles the policy.

### Learning modules (notes in `lessons/`)
10. `./08-cdi.sh install|db|test|status`: local-path storage + CDI, then rebuilds the DB VM on persistent DataVolumes and proves a row survives `virtctl restart`. See `lessons/08-cdi.md`.
11. `./11-monitoring.sh install|test|open|load|alert`: Prometheus and Grafana for the nodes and VMs, with a lab dashboard and two VM alerts. Needs module 08. See `lessons/11-monitoring.md`.
12. `./12-spire.sh install|vm|app|test|gui|lock`: SPIFFE/SPIRE. dbstatus and PostgreSQL in the VM authenticate with short-lived certificates instead of a password. `gui` shows it live in the browser. Needs module 08. See `lessons/12-spire.md`. (09 and 10 are reserved for live migration and egress policy.)
13. `./13-argocd.sh install|test|dbvm|open|status`: Argo CD creates and repairs VMs from `gitops/vms/` in this repo on GitHub. It can also watch the database VM without changing it. See `lessons/13-argocd.md`.
14. `./14-vault.sh install|db|app|test|creds|open|unseal`: Vault gives workloads short-lived database users in exchange for their SPIRE identity. Run `unseal` after every restart of the lab. Needs module 12. See `lessons/14-vault.md`.
15. `./15-kyverno.sh install|report|enforce|test|warn|ui`: Kyverno checks every new VM for a CPU count, memory and an `app` label. It warns first and refuses once you say `enforce`. Running VMs are left alone. `ui` shows policies and reports in the browser. See `lessons/15-kyverno.md`.
16. `./16-ansible.sh install|vms|setup|test|open|ssh|status`: Ansible creates two web VMs and sets up what is inside them, over SSH through the Kubernetes API. Run it again to repair changes made by hand. See `lessons/16-ansible.md`.

`diagram/index.html` is an interactive 3D diagram of every component, with nine flows you can step through. Open it in a browser.

Day to day: `./lab.sh stop` and `./lab.sh start`. They shut the VMs down cleanly, unseal Vault, and start the VMs one at a time.
Both nodes together may use 17 GiB. On a Mac with 24 GiB, quit big apps first: when macOS swaps, VMs hardly boot.
Remove everything: `./99-teardown.sh`.

## Gotchas handled by the scripts
- Node IPs are found by their 192.168.104.x address. The master can get .1, so the scripts never assume .1 is a gateway.
- The KubeVirt operator is applied server-side because its CRD is too large for client-side apply.
- On arm64 the test VM uses an EFI-bootable Ubuntu containerdisk, because CirrOS drops to the UEFI shell.
- Auto port forwarding is turned off, except for master:6443, so the two VMs don't clash.
- Kubernetes is pinned to v1.36. Set `K8S_MINOR` to change it. Check KubeVirt's supported Kubernetes versions before you move up.
