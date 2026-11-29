# Miniflux burns its error budget

**Area:** Workload
**Scenario:** none yet

## Symptom

Miniflux has a service level objective (SLO): 99.5 % of the probes of
`https://miniflux.k8s-flightsim.internal/healthcheck` succeed over 28 days.
The other 0.5 % is the error budget, about 3.4 hours of failed probes.
blackbox-exporter probes every 30 seconds from inside the cluster,
through the Envoy proxies of the Gateway and with a check of the
certificate against the lab CA. The path from the host to the Gateway
VIP is not part of it.

The burn rate says how fast the budget is used. At 1, it lasts exactly
28 days. At 14.4, it is gone in two days.

One of these alerts in ntfy (topic `k8s-flightsim-alerts`):

| Alert | Severity | Burn rate | Budget of 28 days gone in |
|---|---|---|---|
| `MinifluxErrorBudgetBurnFast` | critical | 14.4 over 1 h and 5 min | 2 days |
| `MinifluxErrorBudgetBurnHigh` | critical | 6 over 6 h and 30 min | 5 days |
| `MinifluxErrorBudgetBurnSlow` | warning | 3 over 1 day and 2 h | 10 days |
| `MinifluxErrorBudgetBurnSteady` | warning | 1 over 3 days and 6 h | 28 days |

## Diagnosis

What the probe sees right now:

```bash
P=/api/v1/namespaces/monitoring/services/http:kube-prometheus-stack-prometheus:9090/proxy
kubectl get --raw "$P/api/v1/query?query=probe_success%7Bservice%3D%22miniflux%22%7D" | jq '.data.result[].value[1]'
kubectl get --raw "$P/api/v1/query?query=slo:error_budget_remaining:ratio" | jq '.data.result[].value[1]'
```

A probe with debug output names the step that fails (DNS, TCP, TLS or
the HTTP status):

```bash
kubectl -n monitoring port-forward svc/blackbox-exporter-prometheus-blackbox-exporter 9115 &
curl -s 'http://localhost:9115/probe?module=https_lab&target=https://miniflux.k8s-flightsim.internal/healthcheck&debug=true' | tail -30
kill %1
```

Then follow the path of a request from the outside in:

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://miniflux.k8s-flightsim.internal/healthcheck
kubectl -n gateway get gateway lab                      # PROGRAMMED True?
kubectl -n miniflux get httproute,pods,clusters.postgresql.cnpg.io
kubectl -n miniflux logs deploy/miniflux --tail=30
```

## Cause

Any break on the path counts against the budget: DNS, the Envoy proxies,
an expired or untrusted certificate, Miniflux itself, or its database.
`/healthcheck` answers 200 only while Miniflux reaches PostgreSQL.

## Fix

Fix the component that the diagnosis points to. Typical cases:

1. Miniflux pod not ready: read its logs, check the database cluster.

   ```bash
   kubectl -n miniflux describe pod -l app.kubernetes.io/name=miniflux
   kubectl -n miniflux get clusters.postgresql.cnpg.io miniflux-db
   ```

2. Certificate: check that cert-manager renewed it.

   ```bash
   kubectl -n gateway get certificates
   ```

3. Gateway: check the Envoy proxies.

   ```bash
   kubectl -n envoy-gateway-system get pods
   ```

## Verify

`probe_success` is 1 again. The fast alerts clear within minutes, once
the error rate in their short window falls below the alert threshold. The slow alerts can take up
to six hours. Spent budget comes back only when the failed probes leave
the 28-day window.

## Prevention

- A fast burn pages, a slow burn opens a ticket. Neither fires for a
  single failed probe.
- Spend the budget on purpose: upgrades and drills may use it, a slow
  burn that nobody explains may not.
