# Module 15: Kyverno, rules for VMs

## Why
So far anyone with access can create a VM with 64 CPUs, or one without labels that no network policy can
find. Review in Git helps, but only for what goes through Git. Kyverno checks at the one door everything
uses, the Kubernetes API: `kubectl`, virtctl, Argo CD and scripts all get the same answer.

## The pieces
| Piece | What it does |
|---|---|
| **admission controller** | The API server asks it about every new VM and every change to a VM's size or labels |
| **reports controller** | Compares what already runs with the policies, and writes a PolicyReport for each object |
| **background controller** | Would create or change objects for policies that do so. We have none yet |
| **ValidatingPolicy** | One rule. The conditions are written in CEL, the language Kubernetes uses itself |
| **PolicyException** | "This rule doesn't count for that VM." Only valid in the namespace `kyverno` |

## The rules
| Policy | Rule | What it can do |
|---|---|---|
| `vm-size` | CPUs and memory are stated, 4 CPUs and 4Gi at most | warn or refuse |
| `vm-app-label` | the VM's template has the label `app` | warn or refuse |
| `image-tag` | a pod's image names a version, not `latest` | report only |

In KubeVirt the CPU count is the limit: a guest can't use more CPUs than it has. That is why `vm-size`
looks at `cpu.cores` and not at `resources.limits`.

**Running VMs are left alone.** The two VM rules look at new VMs, and at changes to the size or the labels. An old
VM that breaks a rule can still be started, stopped and deleted.

## Run it
```
./15-kyverno.sh install   # the policies only warn
./15-kyverno.sh report    # what breaks a rule today
./15-kyverno.sh enforce   # refuse from now on
./15-kyverno.sh test      # asks about good and bad VMs, creates none
```
Warn, look at the report, fix, then enforce. In a real cluster weeks can pass between the first step and the last.

## In the browser
```
./15-kyverno.sh ui        # http://localhost:8099, Ctrl+C stops
./15-kyverno.sh ui-off    # removes it and frees its memory
```
This is Policy Reporter, a separate project from the Kyverno team. It adds three small pods to the namespace `kyverno`.
- **Dashboard:** how many checks pass and fail, for each namespace.
- **KyvernoValidatingPolicy**, under Policy Dashboard: the three policies. Click one for its YAML, its mode
  (`Deny` or `Warn`), and which VMs or pods pass or fail.

The page only reads. Rules are still changed in `policies/` and with `enforce` and `warn`. It shows what exists in the
cluster, so a VM that was refused is not on it.

## What to try
1. **Read the report.** `testvm` was created without a label, so it should be on the list. Fix it with
   `kubectl apply -f testvm.yaml` (the file has the label now) and `virtctl restart testvm`.
2. **Get refused.** Ask for more than the lab allows:
   `sed -e 's/cores: 1/cores: 16/' -e 's/name: testvm/name: greedy/' testvm.yaml | kubectl create -f -`
3. **See it from Git.** Copy `gitops/vms/gitvm.yaml` to a new file with other names, take out the line with
   `labels:`, and commit. Argo CD can't sync it and shows the text of the policy. Delete the file again afterwards.
4. **Grant an exception.** Read `policies/exception-bigvm.yaml`, apply it, and create a VM `bigvm` in `demo`.
   Who may write to the namespace `kyverno` decides who can hand out exceptions.
5. **Close a gap.** The rules cover `VirtualMachine`. A bare `VirtualMachineInstance` is a VM too, and gets past
   them. Write a policy that refuses one without an owner (`object.metadata.?ownerReferences`). KubeVirt creates
   an instance for each VM, with the VM as its owner, so those must pass. Start with `Warn`.
6. **Do without Kyverno.** Add this to the `spec` of `vm-size`, and look at `kubectl get validatingadmissionpolicies`:
   ```
   autogen: {validatingAdmissionPolicy: {enabled: true}}
   ```
   Kyverno now hands the rule to the API server, which checks it by itself even while Kyverno is down.
   The price in 1.20: the policy drops out of the reports.

## If Kyverno is down
- **After a crash,** new VMs and changes to a VM's size or labels are refused until it is back. Everything else works, starting and stopping VMs and
  all pods included.
- **After a normal stop,** for example `kubectl scale` to 0, Kyverno signs off first. Until it is back, nothing is checked.
- Emergency exit: `./15-kyverno.sh uninstall`. It also clears up after a broken Kyverno.

## Gotchas
- **Older examples don't work.** Most pages on the web use `ClusterPolicy`. Kyverno 1.20 still stores those, but
  [no longer enforces them](https://kyverno.io/docs/installation/upgrading/). Look for `ValidatingPolicy`.
- **In a match condition, use `request.operation == "CREATE"`,** not `oldObject == null`. Kyverno passes an empty object, not null.
- **Write the API version out.** With `apiVersions: ["*"]` new VMs are checked, but the reports skip them.
- **`install` puts the policies back to warnings.** Run `enforce` again after it.
- **VMs with an instance type** (`spec.instancetype`) are refused by `vm-size`, because their size is stated elsewhere.
- **In the datacenter:** three admission controllers on different servers, the policies in Git under Argo CD, limits per team
  instead of one for all, and image signatures checked with an `ImageValidatingPolicy`.

## Undo
`./15-kyverno.sh warn` goes back to warnings. `./15-kyverno.sh uninstall` removes the policies, the reports and Kyverno. No VM is touched.
