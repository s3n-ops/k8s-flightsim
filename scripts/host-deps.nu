# Installs the host requirements of the lab (just host-deps).
#
#   host-deps.nu [pool_path]  openSUSE Tumbleweed: packages, libvirt, SELinux
#
# Needs Nushell and just first: sudo zypper install nushell just
# Terraform is not packaged for Tumbleweed, see README.md.
# Run it as your own user, it calls sudo. It never touches DNS, the
# firewall or Terraform state.

use lab.nu

const PACKAGES = [
    # KVM and libvirt (qemu:///system)
    "libvirt-daemon-qemu"
    "libvirt-client"
    # virtproxyd: serves the legacy socket libvirt-sock, the only one the
    # Terraform provider dials, and forwards each call to the modular daemon
    "libvirt-daemon-proxy"
    "qemu-x86"
    "qemu-img"
    "dnsmasq"
    # Lab DNS on the host
    "systemd-resolved"
    # Configuration
    "ansible-core"
    # Lab tooling
    "nushell"
    "just"
    "kubernetes-client"
    # PKI and backups
    "age"
    "openssl"
    "rclone"
    "mkcert"
    # SELinux labels for the storage pool
    "policycoreutils-python-utils"
]

# Modular libvirt daemons, started on demand by their sockets.
const DAEMONS = [
    "virtproxyd"
    "virtqemud"
    "virtnetworkd"
    "virtstoraged"
    "virtnodedevd"
    "virtsecretd"
    "virtlogd"
    "virtlockd"
]

# Installs packages, enables libvirt, adds the user to the group libvirt.
def main [
    pool_path?: string # storage pool directory (pool_path in host.tfvars), gets the SELinux label for QEMU
]: nothing -> nothing {
    let pool_path = if ($pool_path | is-empty) { null } else { $pool_path }
    if (^id -u | str trim) == "0" {
        error make --unspanned {msg: "run as your own user, not as root"}
    }
    let os_id = (os-id)
    if $os_id != "opensuse-tumbleweed" {
        error make --unspanned {msg: $"only openSUSE Tumbleweed is supported, found ($os_id)"}
    }
    if $pool_path != null and not ($pool_path | str starts-with "/") {
        error make --unspanned {msg: $"pool_path must be absolute: ($pool_path)"}
    }

    lab info "installing packages"
    ^sudo zypper --non-interactive install ...$PACKAGES

    lab info "enabling the modular libvirt daemons"
    for daemon in $DAEMONS {
        ^sudo systemctl enable --now $"($daemon).socket"
    }

    let user = (^id -un | str trim)
    if "libvirt" not-in (^id -nG | split row " ") {
        lab info $"adding ($user) to the group libvirt, log in again to apply it"
        ^sudo usermod -aG libvirt $user
    }

    if $pool_path != null {
        label-pool ($pool_path | str trim --right --char "/")
    }

    lab pass "host requirements installed"
    print "Still to do by hand, see README.md:"
    if (which terraform | is-empty) {
        print "- Terraform is not packaged for Tumbleweed. With Nix: NIXPKGS_ALLOW_UNFREE=1 nix profile add --impure nixpkgs#terraform"
    }
    print "- systemd-resolved: the lab DNS needs it. Tumbleweed uses NetworkManager without it by default."
    print "- firewalld: open TCP 9000 in the zone libvirt for the backup target, see the section Backups."
    print "- Ansible collections: ansible-galaxy collection install -r ansible/requirements.yml"
    print "- Optional for just check: TFLint and nu-lint, not packaged for Tumbleweed."
}

# ID from /etc/os-release, without quotes.
def os-id []: nothing -> string {
    open /etc/os-release
    | lines
    | parse "{key}={value}"
    | where key == "ID"
    | get value.0?
    | default "unknown"
    | str trim --char '"'
}

# Labels the pool directory virt_image_t, so QEMU may open images outside
# /var/lib/libvirt/images. Only needed while SELinux is enforcing.
def label-pool [pool_path: string]: nothing -> nothing {
    let enforce_file = "/sys/fs/selinux/enforce"
    let enforcing = ($enforce_file | path exists) and ((open --raw $enforce_file | str trim) == "1")
    if not $enforcing {
        lab info $"SELinux is not enforcing, no label needed for ($pool_path)"
        return
    }
    lab info $"labelling ($pool_path) as virt_image_t"
    ^sudo mkdir -p $pool_path
    let spec = $"($pool_path)\(/.*\)?"
    # -a fails when the rule exists, -m then updates it.
    let added = (^sudo semanage fcontext -a -t virt_image_t $spec | complete)
    if $added.exit_code != 0 {
        ^sudo semanage fcontext -m -t virt_image_t $spec
    }
    ^sudo restorecon -R $pool_path
}
