# Velero backups of the lab cluster.
#
#   backup.nu create [name]   back up the cluster, asks first
#   backup.nu list            list backups and the space they use
#   backup.nu restore <name>  restore a backup, asks first
#   backup.nu delete <name>   delete a backup, asks first
#   backup.nu prune [keep]    keep the newest completed backups, asks first
#   backup.nu target-stop     stop the backup target (used by just down)
#
# The backup target is rclone on the host, serving s3_backup_path as S3
# on the lab bridge, from a local directory or an rclone remote. It runs
# while the lab runs, see lab start-cluster.
#
# create also saves an etcd snapshot and /etc/kubernetes/pki of one control
# plane node to etcd_backup_path/<name>.tar.gz.age, encrypted with age to
# the lab key from just secrets and to the recipients in pki.toml.

use lab.nu

const NAMESPACE = "velero"
const SCHEDULE = "velero-daily"
const BARMAN_PLUGIN = "barman-cloud.cloudnative-pg.io"
# CloudNativePG does not leave these phases on its own.
const BARMAN_FINAL_PHASES = ["completed" "failed" "walArchivingFailing"]
const FINAL_PHASES = ["Completed" "PartiallyFailed" "Failed" "FailedValidation"]
# Archive on the control plane node while it is copied to the host.
const NODE_ARCHIVE_PATH = "/var/tmp/k8s-flightsim-etcd-backup.tar.gz"

# Encrypted etcd and PKI archive of a backup.
def etcd-archive [name: string]: nothing -> string { lab etcd-backup-path | path join $"($name).tar.gz.age" }

# Why create skips the etcd and PKI archive, empty when it does not.
def etcd-skip-reason []: nothing -> string {
    if (lab etcd-backup-path | is-empty) {
        "etcd_backup_path is not set in backup.toml"
    } else if not (lab etcd-backup-key-path | path exists) {
        $"no age key at (lab display-path (lab etcd-backup-key-path)), run just secrets"
    } else { "" }
}

# age recipients of the archives: the lab key, which lets just backup check
# each archive, and the recipients in pki.toml as a second way in.
def etcd-recipients []: nothing -> list<string> {
    let lab_key = (lab exec-checked "age-keygen" "-y" (lab etcd-backup-key-path) | str trim)
    ["--recipient" $lab_key] ++ (lab age-recipient-args)
}

# Fails unless an archive decrypts with the lab key and holds the snapshot
# and the cluster CA.
def etcd-verify [file_path: string]: nothing -> nothing {
    let listing = (
        ^age "--decrypt" "--identity" (lab etcd-backup-key-path) $file_path
        | ^tar "-tz"
        | complete
    )
    let files = ($listing.stdout | lines)
    if $listing.exit_code != 0 or "snapshot.db" not-in $files or "pki/ca.crt" not-in $files {
        error make --unspanned {msg: $"etcd archive (lab display-path $file_path) does not decrypt to snapshot.db and pki/: ($listing.stderr | str trim)"}
    }
}

# First control plane node with a healthy etcd member.
def etcd-node []: nothing -> string {
    let healthy = (
        lab control-plane-domains
        | each {|domain| lab node-name $domain }
        | where {|node| (lab node-try $node "sudo -i etcdctl endpoint health").exit_code == 0 }
    )
    if ($healthy | is-empty) {
        error make --unspanned {msg: "no control plane node has a healthy etcd member"}
    }
    $healthy | first
}

# Saves an etcd snapshot and /etc/kubernetes/pki of one control plane node.
# The archive leaves the node only through age, so the host never holds it
# unencrypted.
def etcd-backup [name: string]: nothing -> nothing {
    let recipients = (etcd-recipients)
    let node = (etcd-node)
    let stage = ($NODE_ARCHIVE_PATH | str replace ".tar.gz" "")
    let prepare = ([
        "set -e"
        $"sudo rm -rf ($stage) ($NODE_ARCHIVE_PATH)"
        $"sudo install -d -m 700 ($stage)"
        $"sudo -i etcdctl snapshot save ($stage)/snapshot.db >/dev/null"
        $"sudo etcdutl snapshot status ($stage)/snapshot.db >/dev/null"
        $"sudo tar -czf ($NODE_ARCHIVE_PATH) -C ($stage) snapshot.db -C /etc/kubernetes pki"
        $"sudo rm -rf ($stage)"
        $"sudo chown (lab ssh-user) ($NODE_ARCHIVE_PATH)"
        $"stat -c %s ($NODE_ARCHIVE_PATH)"
    ] | str join "\n")
    let size = (lab node-run $node $prepare | str trim | into int)
    let dir = (lab etcd-backup-path)
    mkdir $dir
    ^chmod "700" $dir
    let target = (etcd-archive $name)
    let partial = $"($target).tmp"
    lab node-shell $node "cat" $NODE_ARCHIVE_PATH | ^age "--encrypt" ...$recipients "--output" $partial
    lab node-run $node $"rm -f ($NODE_ARCHIVE_PATH)" | ignore
    # Only age's exit code counts in this pipeline. age adds a header and
    # 16 bytes per 64 KiB chunk, so a complete copy is larger than the
    # archive, and a broken transfer leaves a smaller file.
    let written = (ls $partial | get 0.size | into int)
    if $written <= $size {
        rm --force $partial
        error make --unspanned {msg: $"etcd backup from ($node) is incomplete: ($written) of ($size) bytes"}
    }
    try { etcd-verify $partial } catch {|error|
        rm --force $partial
        error make --unspanned {msg: $error.msg}
    }
    ^chmod "600" $partial
    mv --force $partial $target
    lab pass $"etcd and PKI of ($node) saved to (lab display-path $target), checked by decrypting"
}

# Phase of a Velero object, empty while Velero has not picked it up.
# Kinds are fully qualified: "backup" alone also names the CloudNativePG kind.
def phase [kind: string, name: string]: nothing -> string {
    let result = (
        ^kubectl -n $NAMESPACE get $"($kind)s.velero.io" $name -o "jsonpath={.status.phase}" | complete
    )
    if $result.exit_code != 0 { "" } else { $result.stdout | str trim }
}

# Items done of all items, e.g. "412/999", empty before Velero counts.
def progress [kind: string, name: string]: nothing -> string {
    let result = (
        ^kubectl -n $NAMESPACE get $"($kind)s.velero.io" $name
            -o "jsonpath={.status.progress.itemsBackedUp}{.status.progress.itemsRestored}/{.status.progress.totalItems}"
        | complete
    )
    let text = ($result.stdout | str trim)
    if $result.exit_code != 0 or $text == "/" { "" } else { $text }
}

# CloudNativePG clusters that archive to the Barman Cloud plugin.
def barman-clusters []: nothing -> table {
    let result = (^kubectl get clusters.postgresql.cnpg.io -A -o json | complete)
    if $result.exit_code != 0 {
        # Without CloudNativePG there is no database to back up.
        if ($result.stderr | str contains "doesn't have a resource type") { return [] }
        error make --unspanned {msg: $"cannot list CloudNativePG clusters: ($result.stderr | str trim)"}
    }
    $result.stdout
    | from json
    | get items
    | where {|cluster| ($cluster.spec.plugins? | default [] | any {|plugin| $plugin.name == $BARMAN_PLUGIN }) }
    | each {|cluster| {namespace: $cluster.metadata.namespace, name: $cluster.metadata.name} }
}

# Base backup of one CloudNativePG cluster through the Barman Cloud plugin.
# Waits until CloudNativePG reports it completed or failed.
def barman-backup [cluster: record<namespace: string, name: string>, backup_name: string]: nothing -> nothing {
    apply-object {
        apiVersion: "postgresql.cnpg.io/v1"
        kind: "Backup"
        metadata: {name: $backup_name, namespace: $cluster.namespace}
        spec: {
            cluster: {name: $cluster.name}
            method: "plugin"
            pluginConfiguration: {name: $BARMAN_PLUGIN}
        }
    }
    mut current = ""
    mut tries = 0
    while $current not-in $BARMAN_FINAL_PHASES and $tries < 120 {
        sleep 5sec
        $tries += 1
        $current = (
            ^kubectl -n $cluster.namespace get backups.postgresql.cnpg.io $backup_name -o "jsonpath={.status.phase}"
            | complete
            | get stdout
            | str trim
        )
    }
    if $current == "completed" {
        lab pass $"database ($cluster.namespace)/($cluster.name) backed up"
    } else {
        let reason = if $current in $BARMAN_FINAL_PHASES {
            $current
        } else if ($current | is-empty) {
            "no result after 10 minutes"
        } else {
            $"still ($current) after 10 minutes"
        }
        error make --unspanned {msg: $"database backup ($cluster.namespace)/($backup_name): ($reason)"}
    }
}

# True if the object exists, whatever its phase.
def exists [resource: string, namespace: string, name: string]: nothing -> bool {
    (^kubectl -n $namespace get $resource $name | complete).exit_code == 0
}

# Template of the daily schedule from the GitOps repository, so manual
# backups cover the same namespaces and volumes.
def schedule-template []: nothing -> record {
    let result = (^kubectl -n $NAMESPACE get schedules.velero.io $SCHEDULE -o json | complete)
    if $result.exit_code != 0 {
        error make --unspanned {msg: $"schedule ($SCHEDULE) not found: ($result.stderr | str trim)"}
    }
    $result.stdout | from json | get spec.template
}

# Waits until a backup or restore has finished. Gives up after 30 minutes.
def wait-final [kind: string, name: string]: nothing -> string {
    mut last = ""
    mut final = ""
    mut tries = 0
    while ($final | is-empty) and $tries < 360 {
        let current = (phase $kind $name)
        let line = $"($current) (progress $kind $name)" | str trim
        if $line != $last and ($current | is-not-empty) {
            lab info $"($kind) ($name): ($line)"
            $last = $line
        }
        if $current in $FINAL_PHASES {
            $final = $current
        } else {
            sleep 5sec
            $tries += 1
        }
    }
    if ($final | is-empty) {
        error make --unspanned {msg: $"($kind) ($name) did not finish within 30 minutes"}
    }
    $final
}

# Fails unless Velero can reach the backup storage.
def require-storage []: nothing -> nothing {
    lab wait-api
    if (lab s3-state) != "active" {
        error make --unspanned {msg: "backup target is not running: set s3_backup_path in backup.toml, run just secrets, then just start and read its output"}
    }
    let result = (
        ^kubectl -n $NAMESPACE get backupstoragelocations.velero.io default -o "jsonpath={.status.phase}"
        | complete
    )
    if $result.exit_code != 0 {
        error make --unspanned {msg: "Velero is not installed (BackupStorageLocation default missing)"}
    }
    if ($result.stdout | str trim) != "Available" {
        error make --unspanned {msg: "Velero cannot reach the backup target yet, try again in a minute"}
    }
}

# Applies a Kubernetes object given as a record.
def apply-object [object: record]: nothing -> nothing {
    let manifest = ($object | to yaml)
    let result = ($manifest | ^kubectl apply -f - | complete)
    if $result.exit_code != 0 {
        error make --unspanned {msg: $"kubectl apply failed: ($result.stderr | str trim)"}
    }
}

# Prints the result and fails unless the phase is Completed.
def report [kind: string, name: string, final: string]: nothing -> nothing {
    if $final == "Completed" {
        lab pass $"($kind) ($name) completed"
    } else {
        lab fail $"($kind) ($name) ended with phase ($final)"
        let details = (
            ^kubectl -n $NAMESPACE get $"($kind)s.velero.io" $name -o "jsonpath={.status}" | complete
        )
        if $details.exit_code == 0 { print ($details.stdout | from json | to yaml) }
        error make --unspanned {msg: $"($kind) ($name): ($final)"}
    }
}

# Stops the backup target. just down calls it before the network goes away.
def "main target-stop" []: nothing -> nothing { lab s3-stop }

# Backs up all namespaces after a confirmation.
def "main create" [
    name: string = ""  # backup name, default manual-<timestamp>
]: nothing -> nothing {
    require-storage
    let backup_name = if ($name | is-empty) {
        $"manual-(date now | format date '%Y%m%d-%H%M%S')"
    } else { $name }
    let spec = (schedule-template | upsert ttl "720h0m0s")
    let excluded = ($spec.excludedNamespaces? | default [] | str join ", ")
    print $"Backup ($backup_name): all namespaces except ($excluded), volumes with Kopia."
    print "CloudNativePG and emptyDir volumes are skipped. Kept for 30 days."
    let etcd_skip = (etcd-skip-reason)
    if ($etcd_skip | is-empty) {
        print $"etcd and PKI: snapshot of one control plane node, encrypted with age, to (lab etcd-backup-path)."
    } else {
        print $"etcd and PKI: skipped, ($etcd_skip)."
    }
    let databases = (barman-clusters)
    # kubectl apply leaves an existing object as it is, so a reused name
    # would report its old result instead of a new backup.
    let taken = (
        [{resource: "backups.velero.io", namespace: $NAMESPACE}]
        | append ($databases | each {|cluster| {resource: "backups.postgresql.cnpg.io", namespace: $cluster.namespace} })
        | where {|target| exists $target.resource $target.namespace $backup_name }
    )
    if ($taken | is-not-empty) {
        let places = ($taken | each {|target| $"($target.namespace)/($target.resource)" } | str join ", ")
        error make --unspanned {msg: $"backup name ($backup_name) is taken in ($places), choose another"}
    }
    if ($etcd_skip | is-empty) and (etcd-archive $backup_name | path exists) {
        error make --unspanned {msg: $"backup name ($backup_name) is taken in (lab etcd-backup-path), choose another"}
    }
    for cluster in $databases {
        print $"Database ($cluster.namespace)/($cluster.name): base backup with Barman first."
    }
    if not (lab confirm "Create the backup?") {
        lab info "cancelled"
        return
    }
    if ($etcd_skip | is-empty) { etcd-backup $backup_name }
    for cluster in $databases { barman-backup $cluster $backup_name }
    apply-object {
        apiVersion: "velero.io/v1"
        kind: "Backup"
        metadata: {name: $backup_name, namespace: $NAMESPACE}
        spec: $spec
    }
    report "backup" $backup_name (wait-final "backup" $backup_name)
}

# All backups, oldest first.
def backups []: nothing -> table {
    let result = (^kubectl -n $NAMESPACE get backups.velero.io -o json | complete)
    if $result.exit_code != 0 {
        error make --unspanned {msg: $"kubectl failed: ($result.stderr | str trim)"}
    }
    $result.stdout
    | from json
    | get items
    | each {|item|
        {
            name: $item.metadata.name
            phase: ($item.status?.phase? | default "New")
            created: ($item.metadata.creationTimestamp | into datetime)
            expires: ($item.status?.expiration? | default "")
            errors: ($item.status?.errors? | default 0)
            warnings: ($item.status?.warnings? | default 0)
        }
    }
    | sort-by created
}

# Space used by the Velero directories of the backup target.
def target-usage []: nothing -> table {
    let target = (lab s3-target)
    if ($target.location | is-empty) { return [] }
    let dirs = (["velero/backups" "velero/kopia"] | each {|dir| $"($target.location)/($dir)" })
    if ($target.remote | is-empty) { return (local-usage $dirs) }
    $dirs | each {|dir|
        # A directory that does not exist yet is no reason to fail the list.
        let size = (try { lab rclone-remote "size" "--json" $dir | from json | get bytes | into filesize } catch { null })
        {directory: $dir, size: $size}
    }
}

# Space used by directories on the host, without those that do not exist.
def local-usage [dirs: list<string>]: nothing -> table {
    $dirs
    | where {|dir| ($dir | is-not-empty) and ($dir | path exists) }
    | each {|dir| {directory: $dir, size: (du $dir | get 0.physical)} }
}

# Lists all backups and the space they use on the backup target and the host.
def "main list" []: nothing -> nothing {
    lab wait-api
    print (backups)
    let archives = if (lab etcd-backup-path | is-empty) { [] } else { glob (etcd-archive "*") }
    if ($archives | is-not-empty) {
        print ($archives | each {|file|
            let entry = (ls $file | first)
            {etcd_archive: ($file | path basename), size: $entry.size, modified: $entry.modified}
        })
    }
    let usage = ((target-usage) ++ (local-usage [(lab etcd-backup-path)]))
    if ($usage | is-empty) { return }
    print $usage
    print "Kopia stores each block once, so backups share space. Deleted backups free space only after the next repository maintenance."
}

# Asks Velero to delete backups. Deleting the Backup object alone would not
# remove the data, and Velero would sync the object back from storage.
def delete-backups [names: list<string>]: nothing -> nothing {
    for name in $names {
        apply-object {
            apiVersion: "velero.io/v1"
            kind: "DeleteBackupRequest"
            metadata: {name: $"($name)-delete-(random uuid | str substring 0..7)", namespace: $NAMESPACE}
            spec: {backupName: $name}
        }
        lab pass $"deletion of ($name) requested"
        let archive = (etcd-archive $name)
        if (lab etcd-backup-path | is-not-empty) and ($archive | path exists) {
            rm $archive
            lab pass $"($archive | path basename) deleted"
        }
    }
}

# Deletes one backup after a confirmation.
def "main delete" [
    name: string  # backup name, see backup.nu list
]: nothing -> nothing {
    require-storage
    if ($name not-in (backups | get name)) {
        error make --unspanned {msg: $"no backup named ($name), see just backups"}
    }
    if not (lab confirm $"Delete backup ($name), its data and its etcd archive?") {
        lab info "cancelled"
        return
    }
    delete-backups [$name]
}

# Keeps the newest completed backups and deletes all others.
def "main prune" [
    keep: int = 1  # number of completed backups to keep
]: nothing -> nothing {
    require-storage
    if $keep < 1 {
        error make --unspanned {msg: "keep at least one backup"}
    }
    let all = (backups)
    let kept = ($all | where phase == "Completed" | last $keep | get name)
    let doomed = ($all | where {|backup| $backup.name not-in $kept })
    if ($doomed | is-empty) {
        lab info "nothing to delete"
        return
    }
    print "Keep:"
    print ($kept | each {|name| $"  ($name)" } | str join "\n")
    print "Delete:"
    print ($doomed | each {|backup| $"  ($backup.name) \(($backup.phase)\)" } | str join "\n")
    if not (lab confirm $"Delete ($doomed | length) backups, their data and their etcd archives?") {
        lab info "cancelled"
        return
    }
    delete-backups ($doomed | get name)
}

# Restores a backup after a confirmation.
def "main restore" [
    name: string  # backup name, see backup.nu list
]: nothing -> nothing {
    require-storage
    let backup_phase = (phase "backup" $name)
    if ($backup_phase | is-empty) {
        error make --unspanned {msg: $"no backup named ($name), see just backups"}
    }
    if $backup_phase not-in ["Completed" "PartiallyFailed"] {
        error make --unspanned {msg: $"backup ($name) has phase ($backup_phase), nothing to restore"}
    }
    let restore_name = $"($name)-(date now | format date '%Y%m%d-%H%M%S')"
    print $"Restore ($restore_name) from backup ($name)."
    print "Missing resources are recreated, existing ones are left as they are."
    print "To bring back a deleted namespace, delete it completely first."
    if not (lab confirm "Start the restore?") {
        lab info "cancelled"
        return
    }
    apply-object {
        apiVersion: "velero.io/v1"
        kind: "Restore"
        metadata: {name: $restore_name, namespace: $NAMESPACE}
        spec: {backupName: $name}
    }
    report "restore" $restore_name (wait-final "restore" $restore_name)
}

def main []: nothing -> nothing { main list }
