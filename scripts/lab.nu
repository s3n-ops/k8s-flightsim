# Shared helpers for the lab scripts. Import with `use`, do not run.
#
# Settings can be overridden with environment variables:
# LIBVIRT_URI, PREFIX, SSH_USER, FLIGHTSIM_DATA_DIR.

export const LAB_ROOT = (path self | path dirname | path dirname)
export const INVENTORY_FILE_PATH = ($LAB_ROOT | path join "ansible" "inventory.yml")

# Lab VMs get rebuilt often, their host keys change.
const SSH_OPTIONS = [
    "-o" "StrictHostKeyChecking=no"
    "-o" "UserKnownHostsFile=/dev/null"
    "-o" "LogLevel=ERROR"
]

# Host settings live outside the repository, in the XDG config directory.
export def config-dir []: nothing -> string {
    $env.FLIGHTSIM_CONFIG_DIR? | default (
        $env.XDG_CONFIG_HOME? | default ($env.HOME | path join ".config") | path join "k8s-flightsim"
    )
}

# Credentials live outside the repository, in the XDG data directory.
export def data-dir []: nothing -> string {
    $env.FLIGHTSIM_DATA_DIR? | default (
        $env.XDG_DATA_HOME? | default ($env.HOME | path join ".local" "share") | path join "k8s-flightsim"
    )
}

# Generated credentials, created by just secrets.
export def secrets-path []: nothing -> string { data-dir | path join "secrets" }

# age key that encrypts and decrypts the etcd backup archives.
export def etcd-backup-key-path []: nothing -> string { secrets-path | path join "etcd-backup-age-key" }

# A path for messages, with the home directory shortened to ~.
export def display-path [path: string]: nothing -> string {
    if ($path | str starts-with $env.HOME) {
        $"~($path | str substring ($env.HOME | str length)..)"
    } else { $path }
}

# The lab scripts write to the cluster, so they always use the operator
# kubeconfig, whatever KUBECONFIG points to in the calling shell.
export-env {
    $env.KUBECONFIG = (data-dir | path join "kubeconfig-operator")
}

# libvirt connection URI.
export def libvirt-uri []: nothing -> string { $env.LIBVIRT_URI? | default "qemu:///system" }
# Name prefix of all libvirt objects.
export def prefix []: nothing -> string { $env.PREFIX? | default "k8s-flightsim" }
# Login user on the nodes.
export def ssh-user []: nothing -> string { $env.SSH_USER? | default "ubuntu" }

#
# Output
#

# Prints a progress message.
export def info [message: string]: nothing -> nothing { print $"(ansi blue_bold)==>(ansi reset) ($message)" }
# Prints a passed check.
export def pass [message: string]: nothing -> nothing { print $"(ansi green_bold)[OK](ansi reset) ($message)" }
# Prints a failed check.
export def fail [message: string]: nothing -> nothing { print $"(ansi red_bold)[FAIL](ansi reset) ($message)" }

# Prints a warning.
export def warn [message: string]: nothing -> nothing { print $"(ansi yellow_bold)[WARN](ansi reset) ($message)" }

# Prints the result of one check and returns it.
export def check [
    ok: bool                # result of the check
    --success: string = ""  # message when ok
    --failure: string = ""  # message when not ok
]: nothing -> bool {
    if $ok { pass $success } else { fail $failure }
    $ok
}

# Asks a yes/no question on the terminal. Only "y" or "yes" confirms.
export def confirm [question: string]: nothing -> bool {
    (input $"($question) [y/N] " | str trim) =~ '^(?i)y(es)?$'
}

# Fails unless every check passed, so the script exits non-zero.
export def finish [...results: bool]: nothing -> nothing {
    let failed = ($results | where {|result| not $result } | length)
    if $failed > 0 {
        error make --unspanned {msg: $"($failed) of ($results | length) checks failed"}
    }
}

#
# libvirt
#

# Runs an external command and returns its stdout. Fails with its stderr
# on a non-zero exit. Use it instead of `^cmd | ignore`: piping into ignore
# swallows the failure of an external command.
export def exec-checked [command: string, ...args: string]: nothing -> string {
    let result = (^$command ...$args | complete)
    if $result.exit_code != 0 {
        error make --unspanned {
            msg: $"`([$command ...$args] | str join ' ')` failed: ($result.stderr | str trim)"
        }
    }
    $result.stdout
}

# virsh against the lab connection. Fails on a non-zero exit.
export def virsh [...args: string]: nothing -> string {
    exec-checked "virsh" "-c" (libvirt-uri) ...$args
}

# All lab domains, control plane first (cp* sorts before w*).
export def domains []: nothing -> list<string> {
    virsh "list" "--all" "--name"
    | lines
    | where {|domain| $domain starts-with $"(prefix)-" }
    | sort
}

# Control plane domains, sorted.
export def control-plane-domains []: nothing -> list<string> {
    domains | where {|domain| $domain starts-with $"(prefix)-cp" }
}

# Worker domains, sorted.
export def worker-domains []: nothing -> list<string> {
    domains | where {|domain| not ($domain starts-with $"(prefix)-cp") }
}

# State of a domain, e.g. "running" or "shut off".
export def domain-state [domain: string]: nothing -> string {
    virsh "domstate" $domain | str trim
}

# Node name of a domain: k8s-flightsim-cp1 -> cp1.
export def node-name [domain: string]: nothing -> string {
    $domain | str replace $"(prefix)-" ""
}

# Waits until a domain is shut off. Forces power off after three minutes.
export def wait-shut-off [domain: string]: nothing -> nothing {
    for _ in 1..60 {
        if (domain-state $domain) == "shut off" { return }
        sleep 3sec
    }
    info $"($domain) did not shut down in time, forcing power off"
    virsh "destroy" $domain | ignore
}

# True when the lab network is defined and running.
export def network-active []: nothing -> bool {
    let result = (^virsh "-c" (libvirt-uri) "net-info" (prefix) | complete)
    $result.exit_code == 0 and ($result.stdout =~ '(?m)^Active:\s+yes')
}

# Shuts down the workers, then the control plane, waits for all and
# stops the lab network. Its definition stays.
export def stop-cluster []: nothing -> nothing {
    info "shutting down workers, then control plane"
    for domain in ((worker-domains) ++ (control-plane-domains)) {
        if (domain-state $domain) == "running" {
            virsh "shutdown" $domain | ignore
        }
    }
    for domain in (domains) { wait-shut-off $domain }
    s3-stop
    if (network-active) {
        info $"stopping network (prefix)"
        virsh "net-destroy" (prefix) | ignore
    }
}

# Starts the lab network, then the control plane, then the workers.
export def start-cluster []: nothing -> nothing {
    if not (network-active) {
        info $"starting network (prefix)"
        virsh "net-start" (prefix) | ignore
    }
    # Without its backup target the cluster still runs, only backups fail.
    try { s3-start } catch {|error|
        warn $"backup target not started, backups will fail: ($error.msg)"
    }
    info "starting control plane, then workers"
    for domain in ((control-plane-domains) ++ (worker-domains)) {
        if (domain-state $domain) != "running" {
            virsh "start" $domain | ignore
        }
    }
}

#
# Backup target
#
# rclone serves a local directory or a path on an rclone remote as S3 to
# the cluster, always under the same address on the lab bridge. It runs as a
# transient systemd user unit while the lab runs: start-cluster starts it,
# stop-cluster stops it. No unit file is written, nothing survives a reboot.

export const S3_PORT = 9000
const S3_BUCKETS = ["velero" "cnpg"]

# Name of the transient user unit.
export def s3-unit []: nothing -> string { $"(prefix)-s3" }

# A value from backup.toml, empty when not configured.
def backup-setting [key: string]: nothing -> string {
    let config_file_path = (config-dir | path join "backup.toml")
    if not ($config_file_path | path exists) { return "" }
    open $config_file_path | get -o $key | default "" | str trim
}

# rclone configuration of the lab. The personal one of the user is not read.
export def rclone-config-path []: nothing -> string { config-dir | path join "rclone.conf" }

# What rclone serves as S3: a local directory when remote is empty, else
# "<remote>:<path>". location is empty when nothing is configured.
export def s3-target []: nothing -> record<remote: string, location: string> {
    let remote = (backup-setting "s3_backup_rclone_remote")
    let path = (backup-setting "s3_backup_path")
    if ($remote | is-empty) {
        if ($path | is-empty) { return {remote: "", location: ""} }
        if not (($path starts-with "/") or ($path starts-with "~")) {
            error make --unspanned {msg: $"backup.toml: s3_backup_path ($path) is not absolute. Without s3_backup_rclone_remote it is a local directory"}
        }
        return {remote: "", location: ($path | path expand)}
    }
    if ($path | is-empty) {
        error make --unspanned {msg: $"backup.toml: s3_backup_rclone_remote is ($remote), but s3_backup_path is empty"}
    }
    {remote: $remote, location: $"($remote):($path)"}
}

# Runs rclone with the configuration of the lab. Fails fast and never asks.
export def rclone-remote [...args: string]: nothing -> string {
    let result = (
        ^rclone "--config" (rclone-config-path) "--ask-password=false"
            "--contimeout" "10s" "--timeout" "30s" "--retries" "1" "--low-level-retries" "1"
            ...$args
        | complete
    )
    if $result.exit_code != 0 {
        error make --unspanned {msg: $"rclone ($args | str join ' ') failed: ($result.stderr | str trim)"}
    }
    $result.stdout
}

# Creates the buckets on the remote. Fails when the remote is not defined
# or not reachable.
def s3-prepare-remote [target: record<remote: string, location: string>]: nothing -> nothing {
    let config = (rclone-config-path)
    if not ($config | path exists) {
        error make --unspanned {msg: $"(display-path $config) not found, just init creates it"}
    }
    if $"($target.remote):" not-in (rclone-remote "listremotes" | lines) {
        error make --unspanned {msg: $"rclone remote ($target.remote) is not defined in (display-path $config)"}
    }
    for bucket in $S3_BUCKETS { rclone-remote "mkdir" $"($target.location)/($bucket)" | ignore }
}

# Directory of the encrypted etcd and PKI archives, empty when not
# configured. It lies outside s3_backup_path, out of the cluster's reach.
export def etcd-backup-path []: nothing -> string {
    let path = (backup-setting "etcd_backup_path")
    if ($path | is-empty) { "" } else { $path | path expand }
}

# Settings from pki.toml (skeleton: conf/pki.skel.toml).
export def pki-config []: nothing -> record {
    let file = (config-dir | path join "pki.toml")
    let defaults = {age_recipients: [], age_recipients_file: "", age_identity_file: ""}
    if ($file | path exists) { $defaults | merge (open $file) } else { $defaults }
}

# age arguments for the recipients in pki.toml, empty when none are set.
# The root CA key and the etcd backups are encrypted to them.
export def age-recipient-args []: nothing -> list<string> {
    let config = (pki-config)
    let inline = ($config.age_recipients | where {|key| ($key | str trim) != "" })
    for key in $inline {
        if not (($key starts-with "age1") or ($key starts-with "ssh-")) {
            error make --unspanned {msg: $"pki.toml: ($key | str substring 0..11)... is not an age or SSH public key"}
        }
    }
    let file_args = if ($config.age_recipients_file | is-empty) { [] } else {
        let path = ($config.age_recipients_file | path expand)
        if not ($path | path exists) {
            error make --unspanned {msg: $"pki.toml: age_recipients_file ($path) does not exist"}
        }
        ["--recipients-file" $path]
    }
    ($inline | each {|key| ["--recipient" $key] } | flatten) ++ $file_args
}

# Address of the host on the lab network, from the libvirt definition.
export def host-ip []: nothing -> string {
    virsh "net-dumpxml" (prefix)
    | parse --regex "<ip address='(?<address>[0-9.]+)'"
    | get address
    | first
}

# State of the backup target unit, e.g. "active" or "inactive".
export def s3-state []: nothing -> string {
    ^systemctl --user is-active (s3-unit) | complete | get stdout | str trim
}

# Writes the S3 keys for rclone to a temporary environment file.
def s3-env-file [secrets_path: string]: nothing -> string {
    let access_key = (open --raw ($secrets_path | path join "velero-s3-access-key") | str trim)
    let secret_key = (open --raw ($secrets_path | path join "velero-s3-secret-key") | str trim)
    # The keys reach rclone through an environment file, not the process
    # list. rclone reads list flags from the environment as CSV, hence the
    # inner double quotes.
    let runtime_dir = ($env.XDG_RUNTIME_DIR? | default "/tmp")
    let env_file_path = ($runtime_dir | path join $"(s3-unit)-(random chars --length 8).env")
    "" | save $env_file_path
    ^chmod "600" $env_file_path
    $"RCLONE_AUTH_KEY='\"($access_key),($secret_key)\"'\n" | save --force $env_file_path
    $env_file_path
}

# Starts the backup target unless it runs or is not configured.
export def s3-start []: nothing -> nothing {
    if (s3-state) == "active" { return }
    let target = (s3-target)
    let secrets_path = (data-dir | path join "secrets")
    let key_file_paths = (
        ["velero-s3-access-key" "velero-s3-secret-key"]
        | each {|name| $secrets_path | path join $name }
    )
    let rclone = (which rclone)
    if ($target.location | is-empty) or ($rclone | is-empty) or ($key_file_paths | any {|file_path| not ($file_path | path exists) }) {
        info "backup target not started: needs s3_backup_path in backup.toml, rclone and just secrets"
        return
    }
    let config_args = if ($target.remote | is-empty) {
        for bucket in $S3_BUCKETS { mkdir ($target.location | path join $bucket) }
        []
    } else {
        s3-prepare-remote $target
        ["--config" (rclone-config-path)]
    }
    let env_file_path = (s3-env-file $secrets_path)
    let address = $"(host-ip):($S3_PORT)"
    let result = (
        ^systemd-run --user --collect --quiet
            $"--unit=(s3-unit)"
            $"--property=EnvironmentFile=($env_file_path)"
            ($rclone | first | get path) "serve" "s3" $target.location "--addr" $address ...$config_args
        | complete
    )
    # rclone has read the file once systemd started it.
    sleep 1sec
    rm --force $env_file_path
    if $result.exit_code != 0 {
        error make --unspanned {msg: $"backup target did not start: ($result.stderr | str trim)"}
    }
    # systemd-run succeeds as soon as rclone is launched, not when it serves.
    if (s3-state) != "active" {
        error make --unspanned {msg: $"rclone exited, see journalctl --user -u (s3-unit)"}
    }
    info $"backup target ($target.location) served as S3 on http://($address)"
}

# Stops the backup target if it runs.
export def s3-stop []: nothing -> nothing {
    if (s3-state) in ["active" "activating" "failed"] {
        info "stopping backup target"
        ^systemctl --user stop (s3-unit) | complete | ignore
    }
}

#
# Nodes
#

# IP address of a node from the Ansible inventory.
export def node-ip [node: string]: nothing -> string {
    open $INVENTORY_FILE_PATH
    | get all.children
    | values
    | each {|group| $group.hosts }
    | reduce {|hosts, all_hosts| $all_hosts | merge $hosts }
    | get -o $node
    | get -o ansible_host
    | default { error make {msg: $"node ($node) not in ($INVENTORY_FILE_PATH)"} }
}

# Runs a command on a node and returns the complete record
# (stdout, stderr, exit_code). Never fails.
export def node-try [node: string, command: string]: nothing -> record {
    ^ssh ...$SSH_OPTIONS $"(ssh-user)@(node-ip $node)" $command | complete
}

# Runs a command on a node and returns its stdout. Fails on a non-zero exit.
export def node-run [node: string, command: string]: nothing -> string {
    let result = (node-try $node $command)
    if $result.exit_code != 0 {
        error make {
            msg: $"($node): `($command)` failed: ($result.stderr | str trim)"
            label: {text: "remote command failed", span: (metadata $command).span}
        }
    }
    $result.stdout
}

# Applies the RBAC of the lab groups with admin.conf on the first control
# plane node. A snapshot taken before the RBAC existed lacks it, and the
# lab kubeconfigs have no rights there until it is applied again.
export def apply-lab-rbac []: nothing -> nothing {
    let node = (control-plane-domains | first | node-name $in)
    let result = (
        open --raw ($LAB_ROOT | path join "ansible" "roles" "lab_access" "files" "rbac.yaml")
        | ^ssh ...$SSH_OPTIONS $"(ssh-user)@(node-ip $node)" "sudo kubectl --kubeconfig /etc/kubernetes/admin.conf apply -f -"
        | complete
    )
    if $result.exit_code != 0 {
        error make --unspanned {msg: $"($node): applying the lab RBAC failed: ($result.stderr | str trim)"}
    }
}

# Interactive SSH session, or a command with output on the terminal.
# The output type stays open: ssh writes straight to the terminal.
export def node-shell [node: string, ...command: string] {
    ^ssh ...$SSH_OPTIONS $"(ssh-user)@(node-ip $node)" ...$command
}

#
# Kubernetes
#

# "True", "False", "Unknown" or "missing".
export def node-ready [node: string]: nothing -> string {
    let result = (^kubectl get node $node -o json | complete)
    if $result.exit_code != 0 { return "missing" }
    $result.stdout
    | from json
    | get status.conditions
    | where type == "Ready"
    | get -o 0.status
    | default "Unknown"
}

# True when the API server answers on the VIP within three seconds.
export def api-ready []: nothing -> bool {
    (^kubectl get --raw /livez --request-timeout=3s | complete).exit_code == 0
}

# Waits until the API server answers on the VIP. Fails after five minutes.
export def wait-api []: nothing -> nothing {
    mut ready = false
    for _ in 1..60 {
        $ready = (api-ready)
        if $ready { break }
        sleep 5sec
    }
    if not $ready {
        error make --unspanned {msg: "API server not reachable after five minutes"}
    }
}

#
# Monitoring
#

const PROMETHEUS_PROXY = "/api/v1/namespaces/monitoring/services/http:kube-prometheus-stack-prometheus:9090/proxy"

# Runs an instant PromQL query through the API server proxy and returns the
# result vector. Returns null when Prometheus is not reachable, for example
# in a snapshot without the monitoring stack.
export def prometheus-query [query: string]: nothing -> any {
    let path = $"($PROMETHEUS_PROXY)/api/v1/query?query=($query | url encode --all)"
    let result = (^kubectl get --raw $path --request-timeout=10s | complete)
    if $result.exit_code != 0 { return null }
    $result.stdout | from json | get data.result
}
