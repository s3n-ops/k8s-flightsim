# Prometheus cannot scrape the control plane

**Area:** Monitoring
**Scenario:** none yet

## Symptom

- Alert `TargetDown` for the jobs `kube-etcd`, `kube-scheduler`,
  `kube-controller-manager` or `kube-proxy`.
- Grafana dashboards for etcd, scheduler and controller-manager are empty.
- The Prometheus targets page shows `connection refused`:

```
Get "http://10.17.3.11:2381/metrics": dial tcp 10.17.3.11:2381: connect: connection refused
```

## Diagnosis

Which targets are down, and why:

```bash
kubectl get --raw "/api/v1/namespaces/monitoring/services/http:kube-prometheus-stack-prometheus:9090/proxy/api/v1/targets?state=active" \
  | jq -r '.data.activeTargets[] | select(.health != "up") | "\(.labels.job) \(.scrapeUrl) \(.lastError)"'
```

Where the components listen, on a control plane node:

```bash
just ssh cp1
sudo ss -tlnp | grep -E ':(2381|10257|10259|10249) '
```

`127.0.0.1:2381` instead of `*:2381` means the port is reachable only from
the node itself.

## Cause

kubeadm binds the metrics endpoints of etcd (2381), controller-manager
(10257), scheduler (10259) and kube-proxy (10249) to `127.0.0.1`.
Prometheus runs on a worker and reaches only the node IP, so every scrape
is refused.

## Fix

Change the cluster configuration first, so `kubeadm upgrade` keeps the
setting, then the running components.

1. Add the flags to the `ClusterConfiguration` that kubeadm keeps in the
   cluster. It is the text under `data.ClusterConfiguration` of the
   ConfigMap `kubeadm-config`. Merge the keys below into the existing
   ones:

   ```bash
   kubectl -n kube-system edit configmap kubeadm-config
   ```

   ```yaml
   controllerManager:
     extraArgs:
       - name: bind-address
         value: 0.0.0.0
   etcd:
     local:
       dataDir: /var/lib/etcd
       extraArgs:
         - name: listen-metrics-urls
           value: http://0.0.0.0:2381
   scheduler:
     extraArgs:
       - name: bind-address
         value: 0.0.0.0
   ```

2. Change the static pod manifests, **one control plane node at a time**.
   The kubelet restarts each pod a few seconds after its manifest changes.
   etcd keeps its quorum as long as only one member restarts at a time.

   ```bash
   just ssh cp1
   cd /etc/kubernetes/manifests
   sudo sed -i 's|--bind-address=127.0.0.1|--bind-address=0.0.0.0|' kube-controller-manager.yaml kube-scheduler.yaml
   sudo sed -i 's|--listen-metrics-urls=http://127.0.0.1:2381|--listen-metrics-urls=http://0.0.0.0:2381|' etcd.yaml
   sudo ss -tlnH | grep -E '\*:(2381|10257|10259) '     # repeat until three lines
   sudo -i etcdctl endpoint health --cluster             # repeat until 3 healthy
   exit
   ```

   Go to the next node only when all three members are healthy again.
   `kubectl wait` on the pods does not help here: the mirror pods keep
   their Ready condition while the kubelet restarts the containers.
   `sudo -i` loads the etcdctl endpoint and certificates from
   `/etc/profile.d/etcdctl.sh`.

   Repeat for `cp2` and `cp3`. Do not leave copies of the manifests in
   `manifests/`: the kubelet starts every file in there as a pod.

3. kube-proxy reads its configuration from a ConfigMap. Set
   `metricsBindAddress: 0.0.0.0:10249` in `config.conf` and restart the
   DaemonSet:

   ```bash
   kubectl -n kube-system edit configmap kube-proxy
   kubectl -n kube-system rollout restart daemonset kube-proxy
   kubectl -n kube-system rollout status daemonset kube-proxy
   ```

## Verify

```bash
just ssh cp1
sudo ss -tlnp | grep -E ':(2381|10257|10259|10249) '    # *:<port> on every line
exit
kubectl get --raw "/api/v1/namespaces/monitoring/services/http:kube-prometheus-stack-prometheus:9090/proxy/api/v1/targets?state=active" \
  | jq -r '.data.activeTargets | group_by(.labels.job)[] | "\(.[0].labels.job) \([.[] | select(.health == "up")] | length)/\(length)"'
```

`kube-etcd 3/3`, `kube-scheduler 3/3`, `kube-controller-manager 3/3` and
`kube-proxy 6/6`. `TargetDown` resolves after the next evaluation.

## Prevention

- New clusters get the settings from
  `ansible/roles/control_plane/templates/kubeadm-init.yaml.j2`.
- `TargetDown` reports a component that stops answering, and the
  `Watchdog` alert shows that alerting itself works.
- Scheduler and controller-manager check the token of every caller. The
  etcd metrics port is plain HTTP without authentication but serves
  metrics only. A NetworkPolicy or host firewall that allows port 2381
  only from the pod network would close it further.
