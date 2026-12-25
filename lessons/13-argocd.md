# Module 13: Argo CD, VMs from Git

## Why
Until now you changed the lab by running a script or `kubectl apply`. The cluster then holds the truth,
and nobody can say who changed what. With GitOps it is the other way round: **the kubelab repo says what
should exist, and Argo CD keeps the cluster equal to it.** A change is a commit, an undo is a revert, and
a rebuilt cluster gets its VMs back from the repo.

## The pieces
| Piece | What it does | In this lab |
|---|---|---|
| **repo-server** | Clones Git and reads the manifests | Looks at GitHub once a minute |
| **application-controller** | Compares Git with the cluster, and syncs | 1 pod |
| **argocd-server** | Web page and API | http://localhost:8096 |
| **Application** | "This folder of this repo belongs in this namespace" | `lab-vms` and `dbvm` |
| **AppProject** | The limits: which repo, namespace and kinds are allowed | One per Application |

## Two VMs, two rules
| | `gitvm` (Application `lab-vms`) | `dbvm` (Application `dbvm`) |
|---|---|---|
| File | anything in `gitops/vms/` | `demo/61-dbvm-spiffe.yaml` |
| Sync | automatic | only when you press Sync |
| Changed by hand | put back within seconds | shown as OutOfSync, nothing else |
| File deleted from Git | VM deleted | VM kept |
| Why | its disk is disposable | its disks hold the database and go when the VM object goes |

## Run it
```
./13-argocd.sh install
./13-argocd.sh test
./13-argocd.sh dbvm      # optional: watch the database VM too
./13-argocd.sh open      # leave it running, use another tab for the rest
```
`dbvm` first checks that the running VM is identical to Git. If it isn't, it shows the difference and stops.

## What to try
1. **Change a VM through Git.** Open `gitops/vms/gitvm.yaml` on GitHub, click the pencil, change `version 1`
   to `version 2`, and commit. Within about a minute Argo CD shows the new commit. The page still says version 1.
2. **Why it does:** a pod is replaced when its template changes, but a VM keeps running. KubeVirt marks it
   `RestartRequired`. See `./13-argocd.sh status`, then run `virtctl -n vms restart gitvm`. Once it has
   booted, the page says version 2.
3. **Drift.** `virtctl -n vms stop gitvm` works, and then the VM starts again. To really stop it, set
   `runStrategy: Halted` in Git.
4. **A new VM.** Copy `gitvm.yaml` to a new file in `gitops/vms/` with other names, and commit. Delete the file and the VM goes too.
5. **Undo.** Revert the commit on GitHub, and restart the VM.
6. In the UI, open `lab-vms`: VirtualMachine -> VirtualMachineInstance -> virt-launcher pod. Only the first is in Git.

## What is not in Argo CD
The Cilium policies and dbstatus stay with their scripts. `07-policy.sh on|off` switches policies by hand,
and Argo CD would switch them right back. dbstatus is `demo/40` plus a patch from module 12, so syncing
`demo/40` alone would bring its password login back. Secrets such as `dbvm-spiffe` must never go into a public repo.
That is the job of a secrets manager such as Vault.

## Gotchas
- **Argo CD reads GitHub, not your folder.** Editing a file on the Mac does nothing until it is on `main`.
- **After `./12-spire.sh vm`, `dbvm` shows OutOfSync.** The script's `kubectl apply` removes Argo CD's label from the VM.
  Run `./13-argocd.sh dbvm` to link it again.
- **`./12-spire.sh uninstall` and `./08-cdi.sh db`** apply the older `demo/50` file, so `dbvm` differs from Git after them. Don't press
  Sync then: it would bring the SPIRE disk back.
- **The protection covers Argo CD only.** `kubectl delete vm dbvm` and `./04-demo.sh clean --delete-database` still delete the database.
- **gitvm shows Suspended:** it is switched off or paused.
- In a datacenter you add company login (SSO), a webhook from Git instead of polling, and reviewed pull requests as the only way to change `main`.
