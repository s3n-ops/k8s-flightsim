# Restore the database to a point in time

**Area:** Backup
**Scenario:** none yet

## Problem

Data in the Miniflux database was changed or deleted by mistake, and the
state from a moment before is needed. The Barman Cloud plugin archives
every WAL segment of `miniflux-db` and takes base backups, so any moment
within the last 7 days can be restored into a **new** cluster. The
running cluster stays untouched.

## Fix

Use the operator kubeconfig: `export KUBECONFIG="$(just kubeconfig operator)"`.

1. Check that WAL archiving works and find the base backups.

   ```bash
   kubectl -n miniflux get clusters.postgresql.cnpg.io miniflux-db \
     -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}{"\n"}'   # ContinuousArchiving=True
   kubectl -n miniflux get backups.postgresql.cnpg.io --sort-by=.metadata.creationTimestamp
   ```

   The target time must lie after the end of a completed base backup.

2. Write the manifest. Set `targetTime` in UTC. The new cluster reads the
   archive of `miniflux-db` and has no archive of its own, so it writes
   nothing into the folder of the original. The NetworkPolicy lets the
   CloudNativePG operator reach it, `miniflux` denies all other ingress.

   ```yaml
   # pitr.yaml
   apiVersion: networking.k8s.io/v1
   kind: NetworkPolicy
   metadata:
     name: miniflux-db-pitr
     namespace: miniflux
   spec:
     podSelector:
       matchLabels:
         cnpg.io/cluster: miniflux-db-pitr
     policyTypes:
       - Ingress
     ingress:
       - from:
           - namespaceSelector:
               matchLabels:
                 kubernetes.io/metadata.name: cnpg-system
         ports:
           - port: 8000
   ---
   apiVersion: postgresql.cnpg.io/v1
   kind: Cluster
   metadata:
     name: miniflux-db-pitr
     namespace: miniflux
   spec:
     instances: 1
     imageName: ghcr.io/cloudnative-pg/postgresql:18.6-system-trixie  # as in miniflux-db
     storage:
       size: 2Gi
       storageClass: local-path
     bootstrap:
       recovery:
         source: origin
         recoveryTarget:
           targetTime: "2026-11-29T15:47:00Z"
     externalClusters:
       - name: origin
         plugin:
           name: barman-cloud.cloudnative-pg.io
           parameters:
             barmanObjectName: backup
             serverName: miniflux-db
   ```

3. Apply it and wait until the cluster is ready.

   ```bash
   kubectl apply -f pitr.yaml
   kubectl -n miniflux get clusters.postgresql.cnpg.io miniflux-db-pitr -w   # Cluster in healthy state
   ```

4. Read or export the data you need from the restored cluster.

   ```bash
   kubectl -n miniflux exec -it miniflux-db-pitr-1 -c postgres -- psql -d miniflux
   kubectl -n miniflux exec miniflux-db-pitr-1 -c postgres -- \
     pg_dump -d miniflux -t entries > entries.sql
   ```

5. Delete the restored cluster and the policy. Its volume goes with it.

   ```bash
   kubectl delete -f pitr.yaml
   ```

## Verify

Write a marker before and after a known moment, restore to that moment,
and compare:

```bash
O="kubectl -n miniflux exec miniflux-db-1 -c postgres -- psql -d miniflux -At"
$O -c "create table pitr_marker (label text, at timestamptz default now())"
$O -c "insert into pitr_marker (label) values ('before')"
$O -c "select now()"                          # use this as targetTime
sleep 60
$O -c "insert into pitr_marker (label) values ('after')"
$O -c "select pg_switch_wal()"                # archive the segment now
```

After steps 2 and 3, the restored cluster holds `before` but not `after`,
and runs on a new timeline:

```bash
R="kubectl -n miniflux exec miniflux-db-pitr-1 -c postgres -- psql -d miniflux -At"
$R -c "select label from pitr_marker"                     # before
$R -c "select timeline_id from pg_control_checkpoint()"   # 2
$O -c "drop table pitr_marker"                            # clean up
```

## Common errors

| Symptom | Cause |
|---|---|
| The new cluster never becomes ready | The NetworkPolicy for the new cluster is missing, the operator cannot reach port 8000 |
| The recovery finds no base backup | `targetTime` lies before the end of the first completed base backup |
| The marker `after` is restored as well | `targetTime` is local time instead of UTC |

## Prevention

- `CNPGWALArchivingFailing` and `CNPGBaseBackupTooOld` report a gap in
  the archive before a restore needs it.
- Restore into a new cluster and compare. The original stays available
  until the restored data is confirmed.
