# Module 11: Prometheus and Grafana

**Goal:** see what the nodes and VMs are doing, keep a week of history, and get an alert when a VM
stops or runs hot. (Snapshots were planned for this module too. They need storage that supports
them, which `local-path` doesn't, so they are left for later.)

## The pieces
| Piece | What it does | In this lab |
|---|---|---|
| **Prometheus** | Collects ("scrapes") numbers from every target each 30 s, stores them, checks the alert rules | 1 pod, 7 days of history on a 5 GiB `local-path` disk |
| **Prometheus Operator** | Turns Kubernetes objects into Prometheus configuration | `ServiceMonitor` = what to scrape, `PrometheusRule` = alerts |
| **node-exporter** | Reads CPU, memory, disk and network of a node | One pod on `master`, one on `worker` |
| **kube-state-metrics** | Turns Kubernetes objects into numbers (pods, requests, node status) | 1 pod |
| **virt-handler** | Asks libvirt about each VM on its node | Already part of KubeVirt. It was only waiting for someone to scrape it |
| **Grafana** | Draws it | Dashboards come from ConfigMaps, so they are code |

**Flow of a VM's CPU number:** QEMU -> libvirt in virt-launcher -> virt-handler `/metrics` -> Prometheus -> Grafana.

**How KubeVirt joins in:** `install` sets `monitorNamespace` and `monitorAccount` in the KubeVirt
object. `virt-operator` then creates its own ServiceMonitor, alert rules and access rights.

## Run it
```
./11-monitoring.sh install
./11-monitoring.sh test
./11-monitoring.sh open     # leave it running, use another tab for the rest
./11-monitoring.sh load     # dbvm's CPUs go to 100% for 4 minutes
./11-monitoring.sh alert    # pauses testvm until the alert fires
```

## What to observe
1. During `load`, compare **VM CPU** with **Node CPU**. The VM is at 100% of its 2 cores, the worker at roughly a third of its 6.
2. **VM waiting for a CPU** shows steal time. It stays low until the VMs together want more cores than the node has. In a datacenter, this is the number that tells you a host is overcommitted.
3. **CPU / Memory promised** is what the scheduler looks at. A node can be idle and still refuse a VM because everything is promised.
4. http://localhost:9090/alerts: an alert goes from inactive to pending (the `for: 1m` wait) to firing.
5. `kubectl -n monitoring get servicemonitor,prometheusrule`: which ones came from the chart, and which from KubeVirt?
6. In Prometheus, type `kubevirt_vmi_` and look through the list. Try `topk(3, rate(kubevirt_vmi_cpu_usage_seconds_total[5m]))`.
7. Other dashboards in Grafana: *Kubernetes / Compute Resources / Node* and *Node Exporter / Nodes*.

## What this can't see
These are numbers from **outside** the guest: CPU, memory, disk and network traffic. They don't show how
full a disk is inside the VM (that needs `qemu-guest-agent` in the guest) or how PostgreSQL is doing (that
needs an exporter such as `postgres_exporter`).

## Gotchas
- **A pod stays Pending:** the worker has no room. `install` prints what is promised. Stop a VM, or give the worker more in `config.env`.
- **Alertmanager is off**, so alerts are shown but not sent anywhere. In a datacenter you turn it on and point it at mail, Slack or your ticket system.
- **etcd, scheduler and controller-manager are not scraped.** kubeadm binds their metrics to 127.0.0.1 on the master. kube-proxy isn't there at all, because Cilium replaces it.
- **Edits in Grafana are lost** when its pod restarts. Change `monitoring/kubelab-dashboard.json` and run `install` again.
- **`load` fails with a timeout:** the Cilium policy is on. Run `./07-policy.sh off`.
- The history lives on the worker's disk. `uninstall` deletes it.
