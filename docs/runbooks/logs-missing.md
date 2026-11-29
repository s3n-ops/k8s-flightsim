# Logs are missing in Loki

**Area:** Monitoring
**Scenario:** none yet

## Symptom

- Alert `FluentBitOutputFailing` in ntfy (topic `k8s-flightsim-alerts`)
  or in Alertmanager: a Fluent Bit pod cannot send logs to Loki.
- Grafana Explore with the data source Loki shows no lines for recent
  minutes, or an error such as `failed to load series`.

## Diagnosis

The commands read the Loki API through the API server proxy. They need
the operator kubeconfig: `export KUBECONFIG="$(just kubeconfig operator)"`.

Is Loki running and ready?

```bash
kubectl -n monitoring get pods -l app.kubernetes.io/name=loki
kubectl get --raw /api/v1/namespaces/monitoring/services/http:loki:3100/proxy/ready
```

What does Fluent Bit report? The errors name the cause, for example
`connection refused`, `HTTP status=429` or `entry too far behind`.

```bash
kubectl -n monitoring get pods -l app.kubernetes.io/name=fluent-bit -o wide
kubectl -n monitoring logs daemonset/fluent-bit --tail=50 | grep -iE 'error|warn|retry'
```

Is the disk under Loki full? local-path does not enforce the 5Gi of the
volume: Loki writes to `/opt/local-path-provisioner` on its node until the
node disk is full.

```bash
kubectl -n monitoring get pod loki-0 -o wide          # NODE
just ssh w3 df -h /opt/local-path-provisioner         # the node from above
```

Does Loki receive anything at all?

```bash
kubectl get --raw "/api/v1/namespaces/monitoring/services/http:loki:3100/proxy/loki/api/v1/labels" | jq .data
```

## Cause

Fluent Bit keeps logs in a small buffer on the node and retries. Logs go
missing when Loki is down, when a NetworkPolicy in `monitoring` blocks
Fluent Bit, when the disk of its node is full, or when Loki rejects
lines: `429` means the ingestion limit is reached, `too far behind` means
the lines are older than Loki accepts.

## Fix

1. Loki not ready: read its log and the events of the pod.

   ```bash
   kubectl -n monitoring logs loki-0 -c loki --tail=50
   kubectl -n monitoring describe pod loki-0
   ```

2. Disk full: the compactor deletes data older than 7 days. A full disk
   before that points to a pod that logs far too much. Find it,
   then fix or scale down that pod.

   ```bash
   kubectl get --raw "/api/v1/namespaces/monitoring/services/http:loki:3100/proxy/loki/api/v1/label/pod/values" | jq -r '.data[]' | head
   ```

3. Connection refused or timeout: check that the pods of `monitoring`
   may reach each other (NetworkPolicy `same-namespace`).

   ```bash
   kubectl -n monitoring get networkpolicy
   ```

4. Fluent Bit hangs after Loki is back: restart it. The tail position
   is stored on the node, so no line is read twice.

   ```bash
   kubectl -n monitoring rollout restart daemonset fluent-bit
   ```

## Verify

```bash
kubectl -n monitoring rollout status daemonset fluent-bit
kubectl get --raw "/api/v1/namespaces/monitoring/services/http:loki:3100/proxy/loki/api/v1/labels" | jq .data
```

In Grafana Explore, `{namespace="monitoring"}` shows lines from the last
minutes. `FluentBitOutputFailing` resolves after ten minutes without
errors.

## Prevention

- `FluentBitOutputFailing` reports a broken delivery while the buffer on
  the node still holds the lines.
- Loki and Fluent Bit are Prometheus targets, so `TargetDown` reports a
  pod that stops answering.
