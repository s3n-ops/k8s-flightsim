# Creates the Kubernetes Secrets that the GitOps repository only references.
# Values are generated once and kept in the data directory outside the
# repository (~/.local/share/k8s-flightsim/secrets), so a rebuilt cluster
# gets the same credentials.

use lab.nu

# Random values, one file each.
const VALUES = [
    "miniflux-admin-password"
    "grafana-admin-password"
    "velero-s3-access-key"
    "velero-s3-secret-key"
    "velero-repo-password"
]

# Path of a stored value. ensure-value creates it first.
def value-file-path [name: string]: nothing -> string { lab secrets-path | path join $name }

# Reports a stored value, or creates it with a random value. An existing
# value is never overwritten.
def ensure-value [name: string]: nothing -> nothing {
    let file_path = (value-file-path $name)
    if ($file_path | path exists) and (open --raw $file_path | is-not-empty) {
        lab info $"exists: (lab display-path $file_path)"
        return
    }
    random chars --length 32 | save --force $file_path
    ^chmod "600" $file_path
    lab pass $"created: (lab display-path $file_path)"
}

# Reports the age key of the etcd backups, or creates it. An existing key
# is never overwritten.
def ensure-etcd-backup-key []: nothing -> nothing {
    let file_path = (lab etcd-backup-key-path)
    if ($file_path | path exists) {
        lab info $"exists: (lab display-path $file_path)"
        return
    }
    lab exec-checked "age-keygen" "--output" $file_path | ignore
    ^chmod "600" $file_path
    lab pass $"created: (lab display-path $file_path)"
}

# Applies a rendered manifest and fails with kubectl's message on error.
def kubectl-apply [manifest: string, what: string]: nothing -> nothing {
    let result = ($manifest | ^kubectl apply -f - | complete)
    if $result.exit_code != 0 {
        lab fail $what
        error make --unspanned {msg: $"kubectl apply failed for ($what): ($result.stderr | str trim)"}
    }
}

# Creates or updates a Secret. Every manifest is rendered first: in a
# pipeline only the last external command's exit code counts.
def apply-secret [
    secret: record<namespace: string, name: string, sources: list<string>>
    --type: string = "Opaque"  # Secret type, e.g. kubernetes.io/tls
]: nothing -> nothing {
    let namespace_yaml = (^kubectl create namespace $secret.namespace --dry-run=client -o yaml)
    kubectl-apply $namespace_yaml $"namespace ($secret.namespace)"
    let secret_yaml = (
        ^kubectl -n $secret.namespace create secret generic $secret.name ...$secret.sources
            $"--type=($type)" --dry-run=client -o yaml
    )
    kubectl-apply $secret_yaml $"secret ($secret.namespace)/($secret.name)"
    lab pass $"secret ($secret.namespace)/($secret.name)"
}

# Short form of the warning in the README, section "Files outside the
# repository".
def print-key-warning []: nothing -> nothing {
    lab warn "These files are the only copy of the keys that encrypt the backups."
    print $"       Back up (lab display-path (lab data-dir)) together with the host."
    print "       Without velero-repo-password, no volume backup can be restored."
    print "       Without etcd-backup-age-key, no etcd archive can be restored."
    print "       For a new value, delete its file and run just secrets again."
    print "       Older backups still need the old value."
}

# Creates all Secrets the GitOps repository references.
def main []: nothing -> nothing {
    mkdir (lab secrets-path)
    ^chmod "700" (lab data-dir) (lab secrets-path)
    for name in $VALUES { ensure-value $name }
    ensure-etcd-backup-key
    print-key-warning

    lab info "waiting for the API server"
    lab wait-api

    # Values are passed as files, so they never show up in the process list.
    apply-secret {
        namespace: "miniflux"
        name: "miniflux-admin"
        sources: [
            "--from-literal=ADMIN_USERNAME=admin"
            $"--from-file=ADMIN_PASSWORD=(value-file-path miniflux-admin-password)"
        ]
    }

    apply-secret {
        namespace: "monitoring"
        name: "grafana-admin"
        sources: [
            "--from-literal=admin-user=admin"
            $"--from-file=admin-password=(value-file-path grafana-admin-password)"
        ]
    }

    apply-lab-ca
    apply-lab-root-ca
    apply-velero
    apply-cnpg-s3
}

# Intermediate CA for the cert-manager ClusterIssuer lab-ca. tls.crt holds
# intermediate and root, so issued certificates carry the full chain. The
# root key stays on the host.
def apply-lab-ca []: nothing -> nothing {
    let pki_dir = (lab data-dir | path join "pki")
    let cert = ($pki_dir | path join "intermediate-ca.crt")
    let key = ($pki_dir | path join "intermediate-ca.key")
    let root = ($pki_dir | path join "root-ca.crt")
    if not ($key | path exists) {
        lab info "no lab PKI yet, skipping the CA secret (run: just pki init)"
        return
    }
    let runtime_dir = ($env.XDG_RUNTIME_DIR? | default "/tmp")
    let chain = ($runtime_dir | path join $"k8s-flightsim-chain-(random chars --length 8).crt")
    (open --raw $cert) + (open --raw $root) | save $chain
    try {
        apply-secret --type "kubernetes.io/tls" {
            namespace: "cert-manager"
            name: "lab-intermediate-ca"
            sources: [$"--from-file=tls.crt=($chain)" $"--from-file=tls.key=($key)"]
        }
    } catch {|error|
        rm --force $chain
        error make --unspanned {msg: $error.msg}
    }
    rm --force $chain
}

# Public root certificate of the lab for blackbox-exporter, which checks
# the certificates of the Gateway against it.
# A ConfigMap, not a Secret: it holds no key.
def apply-lab-root-ca []: nothing -> nothing {
    let root = (lab data-dir | path join "pki" "root-ca.crt")
    if not ($root | path exists) {
        lab info "no lab PKI yet, skipping the root CA ConfigMap (run: just pki init)"
        return
    }
    let namespace_yaml = (^kubectl create namespace monitoring --dry-run=client -o yaml)
    kubectl-apply $namespace_yaml "namespace monitoring"
    let configmap_yaml = (
        ^kubectl -n monitoring create configmap lab-root-ca
            $"--from-file=root-ca.crt=($root)" --dry-run=client -o yaml
    )
    kubectl-apply $configmap_yaml "configmap monitoring/lab-root-ca"
    lab pass "configmap monitoring/lab-root-ca"
}

# S3 credentials and Kopia repository password for Velero. The backup
# target (lab s3-start) reads the same S3 keys. The repository password
# encrypts the volume backups. A rebuilt cluster needs the same password
# to restore them.
def apply-velero []: nothing -> nothing {
    let access_key = (open --raw (value-file-path velero-s3-access-key) | str trim)
    let secret_key = (open --raw (value-file-path velero-s3-secret-key) | str trim)
    let runtime_dir = ($env.XDG_RUNTIME_DIR? | default "/tmp")
    let cloud = ($runtime_dir | path join $"k8s-flightsim-velero-(random chars --length 8)")
    $"[default]\naws_access_key_id=($access_key)\naws_secret_access_key=($secret_key)\n"
    | save $cloud
    ^chmod "600" $cloud
    try {
        apply-secret {
            namespace: "velero"
            name: "velero-s3"
            sources: [$"--from-file=cloud=($cloud)"]
        }
    } catch {|error|
        rm --force $cloud
        error make --unspanned {msg: $error.msg}
    }
    rm --force $cloud
    apply-secret {
        namespace: "velero"
        name: "velero-repo-credentials"
        sources: [$"--from-file=repository-password=(value-file-path velero-repo-password)"]
    }
}

# S3 credentials for the Barman Cloud plugin of CloudNativePG. The S3
# endpoint on the host knows one key pair, so it is the one Velero uses.
def apply-cnpg-s3 []: nothing -> nothing {
    apply-secret {
        namespace: "miniflux"
        name: "cnpg-s3"
        sources: [
            $"--from-file=ACCESS_KEY_ID=(value-file-path velero-s3-access-key)"
            $"--from-file=ACCESS_SECRET_KEY=(value-file-path velero-s3-secret-key)"
        ]
    }
}
