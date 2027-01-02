# Backups are overdue or failing

**Area:** Backup
**Scenario:** none yet

## Symptom

One of these alerts in ntfy (topic `k8s-flightsim-alerts`) or in
Alertmanager:

- `VeleroBackupTooOld`: no successful Velero backup for more than 26 hours.
- `VeleroBackupFailed`: the last backup of a schedule failed.
- `CNPGBaseBackupTooOld`: no Barman base backup for more than 7 hours.
- `CNPGWALArchivingFailing`: the primary cannot archive segments of its
  write-ahead log (WAL).

## Diagnosis

Start with the backup target. All four alerts fire when it is down.

```bash
just status                                     # k8s-flightsim-s3 active?
just ssh w1 curl -s -o /dev/null -w '%{http_code}\n' http://10.17.3.1:9000/   # 403 = reachable
kubectl -n velero get backupstoragelocations    # PHASE Available?
```

Velero:

```bash
just backups
kubectl -n velero get backups.velero.io --sort-by=.metadata.creationTimestamp | tail -5
kubectl -n velero describe backups.velero.io <name>    # Phase, Errors, Warnings
kubectl -n velero logs deploy/velero | grep -iE 'error|level=warn' | tail -20
```

CloudNativePG and Barman:

```bash
kubectl -n miniflux get clusters.postgresql.cnpg.io miniflux-db \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
kubectl -n miniflux get backups.postgresql.cnpg.io --sort-by=.metadata.creationTimestamp | tail -5
kubectl -n miniflux logs miniflux-db-1 -c plugin-barman-cloud | grep -i error | tail -20
```

`ContinuousArchiving=False` points to WAL archiving, a failed `Backup`
object to the base backup. Find the primary with
`kubectl -n miniflux get pods -L role`.

## Cause

Most often the S3 endpoint on the host is not running or not reachable.
It runs only together with the lab. Other causes: expired or changed S3
credentials (`just secrets` not run after a rebuild), a full backup disk,
an unreachable rclone remote, or a Barman folder that already holds WAL
of an older cluster (see `serverName` in `apps/miniflux/database.yaml` of the GitOps
repository).

## Fix

1. Backup target down: start it with the lab.

   ```bash
   just start
   ```

   If it reports that the backup target did not start, fix the reason it
   names. With `s3_backup_rclone_remote` in `backup.toml`, test the remote:

   ```bash
   rclone --config ~/.config/k8s-flightsim/rclone.conf lsd <remote>:<s3_backup_path>
   ```

   If the endpoint runs but the remote fails, read its log:

   ```bash
   journalctl --user -u k8s-flightsim-s3 -n 50
   ```

2. Credentials: apply them again. Existing values stay unchanged.

   ```bash
   just secrets
   ```

3. Disk full: free space in `s3_backup_path` (see
   `~/.config/k8s-flightsim/backup.toml`), or keep fewer Velero backups:

   ```bash
   just backup-prune 3
   ```

4. Then take a backup by hand instead of waiting for the schedule:

   ```bash
   just backup
   ```

## Verify

```bash
just backups                                     # newest backup Completed
kubectl -n miniflux get clusters.postgresql.cnpg.io miniflux-db \
  -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}{"\n"}'   # True
```

The alerts resolve after the next rule evaluation, and ntfy shows a
"resolved" message.

## Prevention

- The alerts above report a backup gap within hours, long before the
  retention of 7 days removes the last good backup.
- Restore a backup now and then. Only a restore shows that a backup is
  complete and readable.
