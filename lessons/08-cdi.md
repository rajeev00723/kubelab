# Module 08: CDI and persistent storage

**Goal:** the PostgreSQL VM keeps its data across `virtctl restart`, stop/start and node reboots.

## Why the current dbvm loses data
`demo/10-dbvm.yaml` boots from a **containerDisk**: an OCI image holding a disk file. Each new
virt-launcher pod gets a fresh copy, and writes go to a throwaway overlay. Restart the VM and you
get the pristine image back, so cloud-init reinstalls PostgreSQL and the `notes` table starts over.

## The pieces
| Piece | What it is | In this lab |
|---|---|---|
| **StorageClass** | Tells Kubernetes how to make volumes | `local-path` (Rancher). A directory per PVC under `/opt/local-path-provisioner` on the node. RWO only, `WaitForFirstConsumer` |
| **PVC / PV** | A claim on storage, and the volume that satisfies it | One per VM disk. KubeVirt stores the disk as `disk.img` inside a Filesystem PVC |
| **CDI** | Containerized Data Importer, an operator that fills PVCs with disk images | Runs in namespace `cdi` |
| **DataVolume (DV)** | CDI's CRD: "a PVC, plus where its content comes from" (`http`, `registry`, `pvc` clone, `upload`, `blank`, `snapshot`) | `dbvm-root` (http: Ubuntu cloud image), `dbvm-pgdata` (blank) |
| **dataVolumeTemplates** | DVs declared inside the VM. They're created with the VM and deleted with it | Both disks in `demo/50-dbvm-persistent.yaml` |
| **StorageProfile** | CDI's auto-generated record of each class's best access/volume mode | We set `accessModes`/`volumeMode` explicitly, so it doesn't matter if CDI doesn't know local-path |

**Flow:** VM created -> DV -> PVC (Pending, WaitForFirstConsumer) -> KubeVirt schedules the VM, which
picks the node -> CDI importer pod downloads the qcow2 to that node's PVC and converts it to raw ->
DV `Succeeded` -> virt-launcher starts with the PVC mounted -> QEMU uses `disk.img`.

Two disks on purpose: OS on `dbvm-root`, database on `dbvm-pgdata` (mounted at
`/var/lib/postgresql`). That split matters later: you can snapshot or clone just the data, resize it,
or rebuild the OS disk without touching it.

## Run it
```
./08-cdi.sh install   # local-path + CDI
./08-cdi.sh db        # swap dbvm to the persistent version, watch the import
./08-cdi.sh test      # insert a row, restart, read it back -> PASS
./08-cdi.sh status    # DVs, PVCs, PVs, and the actual disk files on the node
```

## What to observe
1. `kubectl -n demo get dv -w` during `db`: phases `Pending` -> `PendingPopulation`/`WaitForFirstConsumer` -> `ImportScheduled` -> `ImportInProgress` (with %) -> `Succeeded`.
2. `kubectl -n demo get pods`: a short-lived `importer-prime-...` pod does the download. That's CDI.
3. `kubectl -n demo get pvc dbvm-root -o yaml`: `ownerReferences` points at the DataVolume, and the DV's at the VM. Deleting the VM deletes the disks. Restarting it doesn't.
4. `./08-cdi.sh test`: the launcher pod name and VMI uid change, but the row is still there.
5. `./08-cdi.sh status`: `disk.img` files on the worker. The PV has node affinity to that node, so the VM can now only run there. That's the catch with local storage, and why module 09 (live migration) needs shared RWX storage.
6. Inside the VM (`virtctl -n demo console dbvm`, ubuntu/ubuntu): `lsblk`, `df -h /var/lib/postgresql`, `ls -l /dev/disk/by-id/` (the `serial: pgdata` disk).
7. Bonus: `virtctl -n demo stop dbvm`, then `kubectl -n demo get pvc` (the disks stay), then `virtctl -n demo start dbvm`.

## Gotchas
- If the import fails, read the importer pod log: `kubectl -n demo logs -f -l app=containerized-data-importer`. Common causes: the node can't reach cloud-images.ubuntu.com, or the disk is full (`limactl shell worker df -h /opt`).
- **`./04-demo.sh` is only for the first build.** It would put the old containerDisk dbvm back, so it refuses once the persistent
  disks exist. Use `./07-policy.sh` to switch the policies.
- `./08-cdi.sh db` refuses to replace a dbvm whose persistent disks still exist, and prints how to give the VM its disks back.
- Don't `kubectl delete vm dbvm` unless you want the data gone (dataVolumeTemplates are owned by the VM).
- **VM comes back from a restart with no network** (connections to `db` time out, not refused): KubeVirt gives the VM a new MAC address on each restart, and the network config cloud-init wrote on first boot matches the old one. The `any-mac` line in `bootcmd` fixes this, and also repairs a VM that is already cut off.
