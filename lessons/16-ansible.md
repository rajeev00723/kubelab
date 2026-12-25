# Module 16: Ansible, what is inside the VMs

## Why
Argo CD (module 13) looks after the VM objects: how many CPUs, which disk, switched on or off. It can't see
inside a VM. So far cloud-init did that part, but cloud-init runs once, at the first boot. Change a setting a
week later on 50 VMs, or repair what someone changed by hand, and you need a tool that can run again and again.
That is Ansible: **you describe the result, it compares and changes only what differs.**

| | Creates VMs | Sets up the guest | Repairs it later | Runs |
|---|---|---|---|---|
| **cloud-init** | | at first boot | | in the VM |
| **Argo CD** | from Git | | the VM object only | in the cluster, all the time |
| **Ansible** | from a playbook | over SSH | when you run it | on your Mac, when you say so |

In this module Ansible does both parts, so you see the whole path. In a real setup, let one tool own each part:
Argo CD the VMs, Ansible the guests.

## The pieces
| Piece | File | What it does |
|---|---|---|
| **Inventory** | `ansible/lab.kubevirt.yml` | Which machines there are. Asks Kubernetes for VMs with the label `setup=ansible` |
| **Playbook** | `ansible/vms.yml` | Creates `web1` and `web2`, talks to the Kubernetes API |
| **Playbook** | `ansible/site.yml` | Sets up the guests, talks SSH |
| **Roles** | `ansible/roles/base`, `web` | The steps. `base` is for every VM, `web` for VMs with `app=web` |
| **Variables** | `ansible/group_vars/` | What you are meant to change |

**How it gets in.** The Mac can't reach pod addresses. Each SSH connection goes through `virtctl port-forward`, so
through the Kubernetes API. No port is opened, and without access to the cluster there is no SSH.

## Run it
```
./16-ansible.sh install   # Ansible and an SSH key, in .ansible/ in this folder
./16-ansible.sh vms
./16-ansible.sh setup     # a few minutes the first time, it installs packages
./16-ansible.sh test
./16-ansible.sh open      # both pages in the browser
```
At the end of every run, read the summary. `changed=0` means the VM was already as described.

## What to try
1. **Change something everywhere.** Edit `page_message` in `ansible/group_vars/web.yml`. First
   `./16-ansible.sh setup --check --diff` to see what would happen, then the same without `--check --diff`.
2. **Lose a VM.** `virtctl -n fleet restart web1`. Its disk is a containerDisk, so it comes back empty. Run `setup`:
   web1 is built again, web2 reports `changed=0`.
3. **Add a VM.** Put `web3` in `fleet_vms` in `ansible/group_vars/all.yml`, run `vms`, then `setup`. You didn't list it
   anywhere for SSH. The inventory found it. Check the free memory on the worker first. Remove it with
   `kubectl -n fleet delete vm web3`, because taking a name out of the list deletes nothing.
4. **Meet Kyverno.** Set `fleet_cores: 16`, add a new name to `fleet_vms`, and run `vms`. With module 15 enforcing,
   the playbook stops with the text of the policy.
5. **One at a time.** Add `serial: 1` to the play `Web servers` in `site.yml`. Now web2 is only touched once web1 is
   done, so a bad change stops at the first VM.
6. **Take over gitvm.** Add the label `setup: ansible` and your key (`cat .ansible/id_ed25519.pub`) to
   `gitops/vms/gitvm.yaml`, commit, and restart gitvm. The inventory looks only in `fleet`, so what must change there?

## Gotchas
- **`changed` on every run is a bug.** `command` and `shell` always say changed, unless you tell them when not to
  (`changed_when`). Prefer a module such as `apt`, `service` or `template`.
- **`--check` on an empty VM fails.** The dry run doesn't install nginx, so the next step can't find it.
- **`.ansible/` holds the SSH key.** If you delete it, the VMs don't know the new key. Run `uninstall`, then start again.
- **Automatic updates are off in these VMs.** They would hold apt's lock while Ansible works, and be lost at the next
  restart anyway. Do not copy that to a VM with a real disk. There, `lock_timeout` in the `apt` steps does the waiting.
- **Host keys aren't checked,** because these VMs get a new one at every restart. Turn it on for servers you reach directly.
- **`Wait for SSH` fails.** The VM is still booting, or very slow. `setup` then shows the tunnel's own error and the VM's last
  console lines. Check the Mac too, with `sysctl vm.swapusage`: with several GB in swap, VMs crawl while the worker looks idle.
  Quit big apps, or give the Lima VMs less memory (`limactl edit --memory 5 master` while it is stopped).
  `./lab.sh start` brings the VMs up one at a time and says how long each took.
- **Let `setup` finish.** Stopping it (Ctrl+C) while it installs packages can leave dpkg half done, and the next run says so.
  Fix it with `./16-ansible.sh ssh web1 sudo dpkg --configure -a`, or restart the VM.
- **Not dbvm.** Its password login, certificates and Vault users are set up by `spire/guest-setup.sh`. Two tools that write the
  same files undo each other's work.

## In the datacenter
- The 8 servers themselves are the best use: disks, network, kernel settings and containerd, the same on every machine.
  `node-setup.sh` is that job as a shell script.
- Many VMs through the API server is a load on it. Give Ansible a network path to the VMs instead (Multus and a VLAN).
- Run it from a pipeline or AWX, not from someone's laptop, and let Vault sign short-lived SSH keys.

## Undo
`./16-ansible.sh uninstall` removes the VMs, the namespace `fleet` and `.ansible/`. No other VM is touched.
