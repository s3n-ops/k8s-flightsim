# A certificate is not ready or expires soon

**Area:** Network
**Scenario:** none yet

## Symptom

One of these alerts in ntfy (topic `k8s-flightsim-alerts`) or in
Alertmanager:

- `CertificateNotReady`: a cert-manager `Certificate` has not been Ready
  for 15 minutes.
- `CertificateExpiringSoon`: a certificate expires in less than 14 days.
  cert-manager should have renewed it long before.

Once a certificate has expired, browsers and blackbox-exporter reject the
connection:

```
x509: certificate has expired or is not yet valid
```

## Diagnosis

Which certificates are affected, and why:

```bash
kubectl get certificates -A                       # READY False?
kubectl -n gateway describe certificate miniflux  # Events and conditions
kubectl get certificaterequests -A                # APPROVED, READY, AGE
kubectl get clusterissuer lab-ca                  # READY True?
kubectl describe clusterissuer lab-ca             # reason if not ready
kubectl -n cert-manager logs deploy/cert-manager | grep -iE 'error|fail' | tail -20
```

The intermediate CA that signs the server certificates, on the host:

```bash
just pki                                          # notAfter of both CAs, chain check
```

`kube-prometheus-stack-admission` and the Barman certificates in
`cnpg-system` come from their own self-signed issuers, not from `lab-ca`.

## Cause

cert-manager renews a certificate before it expires: the 90-day server
certificates 30 days before, the Barman certificates 15 days before. If a
renewal fails, the old certificate stays in use until it expires.

Common reasons for a failed renewal:

- The ClusterIssuer `lab-ca` is not ready because the Secret
  `cert-manager/lab-intermediate-ca` is missing, for example after a
  rebuild without `just secrets`.
- The intermediate CA is expired or about to expire. A certificate cannot
  be valid longer than the CA that signed it.
- cert-manager is not running, so nothing renews.

## Fix

1. Intermediate CA expired or close to it: sign a new one, then load it
   into the cluster.

   ```bash
   just pki rotate-intermediate
   just secrets
   ```

2. Secret `lab-intermediate-ca` missing: run `just secrets`.

3. cert-manager not running: check the Application and its pods.

   ```bash
   kubectl -n argocd get application cert-manager
   kubectl -n cert-manager get pods
   ```

4. Once the issuer is ready, cert-manager retries on its own with a
   backoff. To renew a certificate at once, delete its Secret. cert-manager
   issues a new one within seconds. The Gateway serves no certificate for
   that name until then.

   ```bash
   kubectl -n gateway delete secret miniflux-tls
   ```

## Verify

```bash
kubectl get clusterissuer lab-ca                  # READY True
kubectl get certificates -A                       # READY True everywhere
kubectl -n gateway get secret miniflux-tls -o jsonpath='{.data.tls\.crt}' \
  | base64 -d | openssl x509 -noout -enddate      # new notAfter
```

Both alerts resolve after the next evaluation.

## Prevention

- `CertificateExpiringSoon` fires two weeks before a server certificate
  expires, so a failed renewal leaves time to act.
- Prometheus does not see the intermediate CA itself. `just pki` shows
  its expiry. Rotate it with `just pki rotate-intermediate` before the
  year is over.
