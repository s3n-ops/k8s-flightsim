# Runbooks

Kubernetes problems and drills. Incident and disaster runbooks follow
**Symptom → Diagnosis → Cause → Fix → Verify → Prevention**. Drill
runbooks start with the task (Problem) instead of a symptom. The table
shows which runbooks have a scenario that reproduces the problem.

| Runbook | Area | Scenario |
|---|---|---|
| [Node NotReady: kubelet is not running](node-notready-kubelet.md) | Node | `01-kubelet-down` |
| [API server does not start (static pod)](apiserver-static-pod.md) | Control plane | `02-apiserver-manifest` |
| [Cluster DNS is broken (CoreDNS)](coredns-misconfig.md) | Network | `03-coredns-config` |
| [etcd quorum lost](etcd-quorum-loss.md) | Disaster recovery | `04-etcd-quorum-loss` |
| [Cluster upgrade with kubeadm](kubeadm-upgrade.md) | Operations | `05-kubeadm-upgrade` |
| [Back up and restore an etcd snapshot](etcd-snapshot.md) | Backup | `06-etcd-snapshot` |
| [Prometheus cannot scrape the control plane](control-plane-metrics.md) | Monitoring | none yet |
| [Backups are overdue or failing](backup-failing.md) | Backup | none yet |
| [Miniflux burns its error budget](slo-burn.md) | Workload | none yet |
| [A certificate is not ready or expires soon](certificate-expiring.md) | Network | none yet |
| [Logs are missing in Loki](logs-missing.md) | Monitoring | none yet |
| [Restore the database to a point in time](database-pitr.md) | Backup | none yet |

The Fix steps write to the cluster. Use the operator kubeconfig for them:
`export KUBECONFIG="$(just kubeconfig operator)"`.

New runbook: copy [`_template.md`](_template.md).
