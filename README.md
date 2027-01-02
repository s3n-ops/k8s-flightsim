# k8s-flightsim

[![Quality](https://github.com/s3n-ops/k8s-flightsim/actions/workflows/quality.yml/badge.svg?branch=main)](https://github.com/s3n-ops/k8s-flightsim/actions/workflows/quality.yml)

A local Kubernetes lab for practising operations, troubleshooting and
disaster recovery. It works like a flight simulator. Break something on
purpose, fix it, verify it, roll back to a snapshot and repeat.

[Terraform](https://developer.hashicorp.com/terraform) creates six VMs on
libvirt. [Ansible](https://docs.ansible.com) installs a kubeadm cluster
with three control plane nodes and three workers. Argo CD deploys the
platform, monitoring with alerts, logs and a service level objective
(SLO), and a sample application from a separate GitOps repository,
[k8s-flightsim-gitops](https://github.com/s3n-ops/k8s-flightsim-gitops).
[just](https://github.com/casey/just) manages the lab: build, snapshots,
scenarios and backups. You work with the cluster through `kubectl` and
the web UIs.

The cluster is stock Kubernetes: kubeadm on Ubuntu, with containerd and
Calico.

<a href="#observability">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/lab-overview-dark.webp">
    <img src="docs/images/lab-overview-light.webp" width="560" alt="Grafana dashboard Lab overview: status tiles for nodes, etcd, pods, Argo CD, alerts, backups, CPU and memory, then the control plane, database and logs.">
  </picture>
</a>

## What it covers

| Area | In this lab |
|---|---|
| Cluster | kubeadm with three control plane nodes and stacked etcd, three workers, kube-vip, Calico ([Topology](#topology)) |
| GitOps | Argo CD HA, app of apps with sync waves, Renovate for version updates ([GitOps](#gitops)) |
| Access and security | Viewer and operator kubeconfigs, Argo CD accounts, Pod Security Admission, NetworkPolicies, API audit log, Secrets encrypted in etcd, a two-tier lab PKI, no secrets in git ([Access and security](#access-and-security)) |
| Observability | Prometheus, Grafana, Alertmanager with ntfy, logs with Fluent Bit and Loki, an SLO with burn-rate alerts ([Observability](#observability)) |
| Backup and recovery | VM snapshots, Velero with Kopia, PostgreSQL with Barman and point-in-time restore, encrypted etcd and PKI archives ([Backup and recovery](#backup-and-recovery)) |
| Practice | Scenarios that break the cluster on purpose, `just verify`, runbooks with diagnosis and fix ([Scenarios](#scenarios)) |

## Requirements

- Linux with KVM and libvirt 10.1 or later (`qemu:///system`) with the
  modular daemons and `virtproxyd`, user in the group `libvirt`, see
  [Modular libvirt daemons](#modular-libvirt-daemons)
- systemd-resolved on the host, for the lab DNS
- [Terraform](https://developer.hashicorp.com/terraform) 1.9 or later
- [Ansible](https://docs.ansible.com) (`ansible-core`) with the collections
  in `ansible/requirements.yml`
- [Nushell](https://www.nushell.sh) (scripts and `justfile`),
  [just](https://github.com/casey/just), `kubectl`
- [age](https://age-encryption.org) and `openssl`, for the lab PKI
- [rclone](https://rclone.org), for backups
- An SSH key at `~/.ssh/id_ed25519.pub`
- Optional: [mkcert](https://github.com/FiloSottile/mkcert), to trust the
  lab CA on the host
- Optional: [nu-lint](https://codeberg.org/wvhulle/nu-lint) and
  [TFLint](https://github.com/terraform-linters/tflint), used by
  `just check` when installed

On openSUSE Tumbleweed, `just host-deps` installs the packages, enables
libvirt and adds you to the group `libvirt`. Given the pool path, it also
sets the SELinux label the pool needs. It needs Nushell and just first:
`sudo zypper install nushell just`. Tumbleweed does not package
Terraform. With [Nix](https://nixos.org), install it into your profile:
`NIXPKGS_ALLOW_UNFREE=1 nix profile add --impure nixpkgs#terraform`.

CI runs with the tool versions pinned in
`.github/workflows/quality.yml`. Terraform creates everything through the
libvirt API, so building the lab needs no root permissions. Only
`just pki trust` and `just pki untrust` run `sudo`, to change the system
trust store.

### Modular libvirt daemons

k8s-flightsim requires the modular libvirt daemons and `virtproxyd`.
libvirt is replacing the monolithic `libvirtd` with one daemon per driver,
such as `virtqemud` and `virtnetworkd`. The Terraform provider connects
only to the socket `/var/run/libvirt/libvirt-sock`. With the modular
daemons, `virtproxyd` serves this socket and forwards each call to the
right daemon. Check the mode with
`systemctl is-active virtqemud.socket libvirtd.socket`.

openSUSE Tumbleweed uses the modular daemons by default. `just host-deps`
installs `virtproxyd` (package `libvirt-daemon-proxy`) and enables the
sockets. See
[SUSE: modular daemons](https://documentation.suse.com/sles/16.1/html/SLES-virtualization-libvirt/index.html#libvirt-modular-daemon).

Arch Linux ships both modes, and the
[ArchWiki](https://wiki.archlinux.org/title/Libvirt#Daemon) still starts
`libvirtd`. Switch to the modular daemons before the first `just up`:
shut down all VMs and run the commands below in Bash. They follow
[libvirt: switching to modular daemons](https://libvirt.org/daemons.html#switching-to-modular-daemons).

```bash
sudo systemctl disable --now libvirtd.service libvirtd{,-ro,-admin,-tcp,-tls}.socket
for drv in qemu network nodedev nwfilter secret storage proxy; do
  sudo systemctl enable virt${drv}d.service
  sudo systemctl enable --now virt${drv}d{,-ro,-admin}.socket
done
```

VM, network and pool definitions stay in place.

## Quick start

Clone both repositories into the same parent directory:

```bash
git clone https://github.com/s3n-ops/k8s-flightsim.git
git clone https://github.com/s3n-ops/k8s-flightsim-gitops.git
cd k8s-flightsim
```

`just init` creates the host settings in `~/.config/k8s-flightsim/` from
the skeletons in `conf/`. It never overwrites an existing file. Then
install the Ansible collections:

```bash
just init
ansible-galaxy collection install -r ansible/requirements.yml
```

Edit the new files before you build the lab:

- `host.tfvars`: set `pool_path`
- `backup.toml`: set `s3_backup_path` and `etcd_backup_path`
- `rclone.conf`: only for backups on a NAS or another remote, see
  [Backups on a remote](#backups-on-a-remote)
- `pki.toml`: add your age recipients for the root key, see
  [Certificates](#certificates). Without recipients, `just pki init` asks for a passphrase.

Build the lab:

```bash
just pki init           # lab root and intermediate CA
just up                 # VMs, Kubernetes, snapshot "base"
just pki trust          # trust the lab root CA on this host (optional)
just secrets            # generate credentials, create the Secrets
just argocd             # Argo CD and the app of apps
just snapshot platform  # snapshot once all Applications are healthy
```

Point `kubectl` at the lab. `just kubeconfig` prints the path of the
kubeconfig.

```bash
# Bash
export KUBECONFIG="$(just kubeconfig)"
```

```nu
# Nushell
$env.KUBECONFIG = (just kubeconfig)
```

```bash
# direnv: .envrc in the parent directory of both repositories
export KUBECONFIG="$HOME/.local/share/k8s-flightsim/kubeconfig"
```

```bash
kubectl get nodes
```

This kubeconfig only reads. To change something by hand, switch to the
operator kubeconfig. The `just` recipes use it on their own. Both are
valid for 30 days, `just kubeconfig-renew` issues new ones. See
[Access with two kubeconfigs](#access-with-two-kubeconfigs).

```bash
export KUBECONFIG="$(just kubeconfig operator)"
```

## Usage

`just` manages the lab. Each recipe hands its work to one tool:

```mermaid
flowchart LR
    just["just"]
    tf["Terraform"]
    ansible["Ansible"]
    virsh["virsh"]
    scenarios["Scenario scripts<br/>ssh, kubectl"]
    pki["PKI script<br/>age, openssl, mkcert"]
    kubectl["kubectl"]
    libvirt["libvirt<br/>network, VMs, snapshots"]
    cluster["Kubernetes cluster"]

    just -- "infra, down" --> tf --> libvirt
    just -- "snapshot, reset, start, stop" --> virsh --> libvirt
    just -- "bootstrap, upgrade" --> ansible --> cluster
    just -- "scenario, verify" --> scenarios --> cluster
    just -- "secrets, argocd, backup, restore" --> kubectl --> cluster
    just -- "pki" --> pki
```

`just up` runs `infra`, `bootstrap` and `snapshot base` in a row.
`just rebuild` runs `down` and `up`.

```bash
just status             # VMs, network, nodes and system pods
just stop               # shut down VMs, backup target and network
just start              # start them again, wait for the API
just ssh cp1            # SSH into a node

just scenarios          # list scenarios
just scenario 01        # break the cluster, read the task
just hint 01            # hint
just verify 01          # solved?
just solution 01        # runbook with the solution
just reset              # back to "base"

just snapshot pre-x     # your own snapshot
just reset pre-x

just rebuild            # delete everything and build it again
just down               # delete everything, snapshots included
```

`just` without arguments lists all recipes.

### Web UIs

| UI | URL | Login |
|---|---|---|
| Argo CD | <https://argocd.k8s-flightsim.internal> | `operator`, password from `just argocd-password`; `viewer`, password from `just argocd-password viewer` |
| Miniflux | <https://miniflux.k8s-flightsim.internal> | `admin`, password from `just miniflux-password` |
| Grafana | <https://grafana.k8s-flightsim.internal> | `admin`, password from `just grafana-password` |
| ntfy | <https://ntfy.k8s-flightsim.internal/k8s-flightsim-alerts> | none |

The names resolve through the lab DNS, see [Topology](#topology).

All four run behind Envoy Gateway with certificates from the lab CA. After
`just pki trust`, browsers that use the updated trust stores show no
certificate warning. There is no Kubernetes Dashboard. Use `kubectl` and
`just status` instead. `kubectl` reads only, unless you switch to the
operator kubeconfig, see [Access and security](#access-and-security).

```mermaid
flowchart LR
    browser["Browser"]
    vip["kube-vip<br/>10.17.3.100"]
    gateway["Envoy Gateway<br/>Gateway gateway/lab"]
    argocd["argocd-server"]
    miniflux["Miniflux"]
    grafana["Grafana<br/>Prometheus, Alertmanager"]
    ntfy["ntfy<br/>alerts"]
    db["CloudNativePG<br/>Cluster miniflux-db"]
    storage["local-path<br/>StorageClass"]

    browser -- "*.k8s-flightsim.internal" --> vip --> gateway
    gateway -- "HTTPRoute argocd" --> argocd
    gateway -- "HTTPRoute miniflux" --> miniflux --> db --> storage
    gateway -- "HTTPRoute grafana" --> grafana
    gateway -- "HTTPRoute ntfy" --> ntfy
```

### Command line

```bash
kubectl -n argocd get applications          # SYNC and HEALTH per Application
kubectl -n argocd describe application miniflux
kubectl -n miniflux get clusters.postgresql.cnpg.io,pods
```

With the optional [Argo CD CLI](https://argo-cd.readthedocs.io/en/stable/cli_installation/):

```bash
argocd login argocd.k8s-flightsim.internal --grpc-web --username operator --password "$(just argocd-password)"
argocd app list
argocd app sync miniflux
```

## Topology

```mermaid
%%{init: {"flowchart": {"wrappingWidth": 260}}}%%
flowchart LR
    host["Workstation<br/>just, kubectl,<br/>Terraform, Ansible"]

    subgraph net["libvirt network k8s-flightsim, 10.17.3.0/24"]
        apivip["API VIP .10<br/>api.k8s-flightsim.internal"]
        gwvip["Gateway VIP .100<br/>*.k8s-flightsim.internal"]
        subgraph cp["Control plane, stacked etcd, kube-vip"]
            direction TB
            cp1["cp1 .11<br/>etcd, API server"]
            cp2["cp2 .12<br/>etcd, API server"]
            cp3["cp3 .13<br/>etcd, API server"]
            cp1 ~~~ cp2 ~~~ cp3
        end
        subgraph workers["Workers, Envoy proxies"]
            direction TB
            w1["w1 .21"]
            w2["w2 .22"]
            w3["w3 .23"]
            w1 ~~~ w2 ~~~ w3
        end
    end

    host --> apivip & gwvip
    apivip --> cp
    gwvip --> workers
```

[kube-vip](https://kube-vip.io) runs on the control plane nodes and
announces both virtual IPs by
[ARP](https://en.wikipedia.org/wiki/Address_Resolution_Protocol). The API
VIP leads to the API servers, the gateway VIP to the Envoy proxies on the
workers.

| Role | Count | vCPU | RAM | Disk | Data disk |
|---|---|---|---|---|---|
| Control plane | 3 | 2 | 3.5 GiB | 20 GiB | |
| Worker | 3 | 2 | 3.5 GiB | 30 GiB | 20 GiB |
| **Total** | 6 | 12 | 21 GiB | 150 GiB | 60 GiB |

All disks are thin provisioned. The data disk of each worker is mounted on
`/var/lib/longhorn` and holds the [Longhorn](https://longhorn.io) volumes.
`just storage` prepares it on a running cluster.

Sizes and addresses are in `terraform/variables.tf`. `just usage` shows
how much of the pool is in use.

The lab network serves DNS for `k8s-flightsim.internal`. `api` and the
node names have their own records. Every other name points to the gateway
VIP. libvirt registers the domain with systemd-resolved on the host, so
the host resolves lab names without any configuration of its own.

| Component | Pinned in |
|---|---|
| Ubuntu LTS, minimal cloud image | `terraform/variables.tf` |
| Kubernetes, including the upgrade target | `ansible/group_vars/all.yml` |
| containerd | Ubuntu package |
| Calico, kube-vip | `ansible/group_vars/all.yml` |
| Terraform provider dmacvicar/libvirt | `terraform/versions.tf` |
| Everything Argo CD deploys | the GitOps repository |

Versions are pinned only in these files, never in this README.

## Scenarios

| ID | Type | Level | Topic | Runbook |
|---|---|---|---|---|
| [01-kubelet-down](scenarios/01-kubelet-down/README.md) | Incident | easy | Worker reports `NotReady` | [node-notready-kubelet](docs/runbooks/node-notready-kubelet.md) |
| [02-apiserver-manifest](scenarios/02-apiserver-manifest/README.md) | Incident | medium | API server on cp1 does not start | [apiserver-static-pod](docs/runbooks/apiserver-static-pod.md) |
| [03-coredns-config](scenarios/03-coredns-config/README.md) | Incident | medium | Services cannot be reached by name | [coredns-misconfig](docs/runbooks/coredns-misconfig.md) |
| [04-etcd-quorum-loss](scenarios/04-etcd-quorum-loss/README.md) | Disaster | hard | Two control plane nodes destroyed | [etcd-quorum-loss](docs/runbooks/etcd-quorum-loss.md) |
| [05-kubeadm-upgrade](scenarios/05-kubeadm-upgrade/README.md) | Drill | medium | Cluster upgrade with kubeadm | [kubeadm-upgrade](docs/runbooks/kubeadm-upgrade.md) |
| [06-etcd-snapshot](scenarios/06-etcd-snapshot/README.md) | Drill | easy | Take an etcd snapshot | [etcd-snapshot](docs/runbooks/etcd-snapshot.md) |

Incident and disaster runbooks follow the same structure: Symptom,
Diagnosis, Cause, Fix, Verify, Prevention. Drill runbooks start with the
task (Problem) instead of a symptom.
[`scenarios/README.md`](scenarios/README.md) describes
the types, the layout of a scenario and how to add one.

## GitOps

The desired state of the cluster lives in the
[k8s-flightsim-gitops](https://github.com/s3n-ops/k8s-flightsim-gitops)
repository. It holds only manifests. Argo CD runs in HA mode and applies
them as an app of apps, in sync waves that wait for each Application to
become healthy. `just argocd` installs Argo CD from the local checkout in
`../k8s-flightsim-gitops`.

```mermaid
flowchart LR
    branch["Branch"]
    pr["Pull request<br/>check validate"]
    github["main<br/>k8s-flightsim-gitops"]
    install["just argocd"]
    argocd["Argo CD HA<br/>Application root"]

    subgraph waves["Applications in sync-wave order"]
        direction TB
        w10["wave -10<br/>local-path-provisioner"] --> w8["wave -8<br/>cert-manager"]
        w8 --> w7["wave -7<br/>cert-manager-issuers,<br/>kube-prometheus-stack"]
        w7 --> w6["wave -6<br/>envoy-gateway, loki,<br/>blackbox-exporter"]
        w6 --> w5["wave -5<br/>cloudnative-pg, fluent-bit"] --> w4["wave -4<br/>gateway, barman-cloud"]
        w4 --> w3["wave -3<br/>velero, alerting,<br/>dashboards"] --> w0["wave 0<br/>miniflux"]
    end

    branch --> pr -- "squash merge" --> github
    install -- "installs" --> argocd
    github -- "watched by" --> argocd -- "syncs" --> waves
```

Changes reach `main` only through pull requests that pass the `validate`
check and are squash merged. The
[README of the GitOps repository](https://github.com/s3n-ops/k8s-flightsim-gitops#readme)
describes the Applications, their projects and sources.

[Renovate](https://docs.renovatebot.com) opens a pull request in the GitOps
repository when a new version of a chart, an image or an action is at
least 14 days old. Nothing merges on its own.

## Access and security

The cluster limits what people and pods may do, uses its own CA for
HTTPS, and keeps credentials out of git.

### Access with two kubeconfigs

Daily work only reads. The kubeconfig that `just kubeconfig` prints
belongs to the group `lab:viewers`, which reads everything except
Secrets. Writing takes a deliberate step: the operator kubeconfig of the
group `lab:operators`, which is cluster-admin. A `kubectl delete` in the
wrong shell then fails instead of changing the cluster. This is the
principle of least privilege.

The kubeconfigs hold client certificates from `kubeadm kubeconfig user`,
because single sign-on would need an identity provider as a new
dependency. Kubernetes cannot revoke a client certificate, so they are
valid for 30 days only. After that, `kubectl` fails to authenticate, and
`just kubeconfig-renew` issues new ones. `admin.conf` stays on the
control plane nodes as the break-glass account:
`just ssh cp1`, then `sudo kubectl --kubeconfig /etc/kubernetes/admin.conf`.

Argo CD has the local accounts `operator` and `viewer`. The built-in
`admin` is disabled. `just secrets` creates their passwords.

Snapshots taken before this setup lack its RBAC, so `just reset` applies
it again.

### Pod Security and network policies

Every namespace that Argo CD creates enforces a Pod Security level:
`restricted` where the pods allow it, `privileged` for node-exporter,
Fluent Bit, the Velero node agent and the local-path helper pods. In
`miniflux` and `monitoring`, NetworkPolicies deny all incoming
connections except the ones the pods need. The
[README of the GitOps repository](https://github.com/s3n-ops/k8s-flightsim-gitops#security)
lists the levels and the allowed connections.

### Audit log and encrypted Secrets

The API server writes an audit log on every control plane node: who
created, changed or deleted what, and every access to a Secret. Request
and response bodies are never logged. The policy is
`ansible/roles/control_plane/files/audit-policy.yaml`. Fluent Bit sends
the log to Loki, so Grafana Explore answers "who changed this?":

```
{job="audit"} | json | verb=~"create|update|patch|delete"
```

Secrets are stored encrypted in etcd (`secretbox`). The key is generated
on the host, `~/.local/share/k8s-flightsim/secrets/etcd-encryption-key`,
and copied to the control plane nodes. A new cluster gets both settings
from `kubeadm init`. `just harden` adds them to a running cluster: it
restarts one API server at a time and writes every Secret again, so the
old ones are encrypted as well.

### Certificates

The lab runs its own two-tier PKI, like an internal company CA:

```mermaid
flowchart LR
    subgraph host["Workstation"]
        root["Root CA, 10 years<br/>key encrypted with age"]
        inter["Intermediate CA, 1 year"]
        trust["Host trust stores"]
    end
    subgraph cluster["Cluster"]
        secret["Secret<br/>cert-manager/lab-intermediate-ca"]
        issuer["ClusterIssuer lab-ca"]
        certs["Certificates, 90 days<br/>one per hostname"]
        gateway["Gateway gateway/lab"]
    end

    root -- "signs" --> inter
    root -- "just pki trust" --> trust
    inter -- "just secrets" --> secret --> issuer -- "issues" --> certs --> gateway
```

| CA | Lifetime | Key | Name constraints |
|---|---|---|---|
| Root | 10 years[^root] | on the host only, encrypted with age | `k8s-flightsim.internal`, no IP addresses |
| Intermediate | 1 year | on the host and in the cluster (cert-manager) | same |
| Server certificates | 90 days, renewed by cert-manager | in the cluster | one per hostname, no wildcard |

[^root]: Ten years is the default root lifetime of common CA tools such as
    mkcert and smallstep step-ca. A production PKI keeps the root key
    differently: offline in a hardware security module, used only
    in a documented key ceremony, with revocation published as CRL or OCSP.
    The lab keeps the key encrypted on the workstation and publishes no
    revocation.

The root key never reaches the cluster. If the cluster is compromised,
only the intermediate CA is lost. Rotate it, and the host keeps trusting
the root. The name constraints limit both CAs to names under
`k8s-flightsim.internal`. A certificate for any other domain or for an IP
address fails validation, even though the root is in the host trust store.

`just pki init` encrypts the root key with
[age](https://age-encryption.org) to the recipients in
`~/.config/k8s-flightsim/pki.toml` (age or SSH public keys, inline or as a
recipients file). Only the holder of a matching identity can sign a new
intermediate. The identity can live in a file, in a password manager or on
a YubiKey (`age-plugin-yubikey`). Without recipients, `just pki init` asks
for a passphrase instead. The decrypted root key stays in memory and is
never written to disk.

```bash
just pki init                  # root and intermediate CA
just pki                       # status: expiry, constraints, chain check
just pki rotate-intermediate   # yearly, decrypts the root key with your identity
just pki trust                 # trust the root CA on this host
just pki untrust               # remove it again
```

`just pki trust` and `just pki untrust` hand the work to
[mkcert](https://github.com/FiloSottile/mkcert). Its README lists the
[trust stores it updates](https://github.com/FiloSottile/mkcert#supported-root-stores).
mkcert only gets a copy of the root certificate, never a key, so it cannot
issue certificates of its own.

> [!IMPORTANT]
> Keep the age identity or the passphrase safe. Without it, a new
> intermediate needs a new root, and every host has to trust the new root.

### No secrets in git

The repositories hold no secrets, not even encrypted ones. `just secrets`
generates credentials on the host and creates them in the cluster. A
rebuilt cluster gets the same credentials. The keys that encrypt the
backups exist only on the host, see
[Files outside the repository](#files-outside-the-repository).

## Observability

[kube-prometheus-stack](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack)
runs Prometheus, Alertmanager and Grafana in the namespace `monitoring`.
Prometheus scrapes the nodes, the control plane, Argo CD, cert-manager,
Envoy Gateway, CloudNativePG, Velero, Loki and Fluent Bit.
Grafana shows the dashboards of the chart for Kubernetes, the nodes and
etcd, plus dashboards for CloudNativePG, Envoy Gateway and the Miniflux
SLO. The dashboard Lab overview answers three questions at a glance: is
everything running, what does the cluster use, and what might go wrong.
Its tiles reflow with the window width.

[Fluent Bit](https://fluentbit.io) runs on every node and sends the
container logs and the journal of kubelet and containerd to
[Loki](https://grafana.com/oss/loki/). Loki keeps them for 7 days. The
logs of a pod stay available after the pod is gone. In Grafana, open
Explore, choose the data source Loki and query by label:

```
{namespace="miniflux"}                       all Miniflux and database pods
{namespace="miniflux", container="postgres"}  PostgreSQL only
{job="journal", unit="kubelet.service"}       kubelet on every node
```

The button Live in Explore follows new lines as they arrive, like
`kubectl logs -f` across all matching pods.

```mermaid
flowchart LR
    targets["Nodes, control plane,<br/>platform components"]
    blackbox["blackbox-exporter<br/>probes Miniflux and DNS"]
    prometheus["Prometheus<br/>rules, 7 days of data"]
    alertmanager["Alertmanager"]
    ntfy["ntfy<br/>topic k8s-flightsim-alerts"]
    grafana["Grafana<br/>dashboards, Explore"]
    fluentbit["Fluent Bit on every node<br/>container logs, journal"]
    loki["Loki<br/>7 days of logs"]

    targets -- "scrape" --> prometheus
    blackbox -- "scrape" --> prometheus
    prometheus -- "alerts" --> alertmanager -- "webhook" --> ntfy
    grafana -- "queries" --> prometheus
    fluentbit -- "push" --> loki
    grafana -- "queries" --> loki
```

### Alerts

Alertmanager delivers every alert to [ntfy](https://ntfy.sh), a push
service that runs in the cluster. Open
<https://ntfy.k8s-flightsim.internal/k8s-flightsim-alerts> to see them.
Nothing leaves the lab. The `Watchdog` alert always fires. It shows that
Prometheus evaluates its rules and reaches Alertmanager. The lab does not
deliver it to ntfy.

The chart brings the common rules for Kubernetes, nodes and etcd. The lab
adds its own, each with a link to its runbook:

| Alert | Fires when | Runbook |
|---|---|---|
| `VeleroBackupTooOld`, `VeleroBackupFailed` | the daily backup is overdue or failed | [backup-failing](docs/runbooks/backup-failing.md) |
| `CNPGBaseBackupTooOld`, `CNPGWALArchivingFailing` | the database backup is overdue or WAL archiving fails | [backup-failing](docs/runbooks/backup-failing.md) |
| `CertificateNotReady`, `CertificateExpiringSoon` | a certificate has not been ready for 15 minutes or expires in less than 14 days | [certificate-expiring](docs/runbooks/certificate-expiring.md) |
| `FluentBitOutputFailing` | Fluent Bit cannot send logs to Loki for ten minutes | [logs-missing](docs/runbooks/logs-missing.md) |
| `CoreDNSResolutionFailing` | CoreDNS does not resolve a Service name for two minutes | [coredns-misconfig](docs/runbooks/coredns-misconfig.md) |
| `MinifluxErrorBudgetBurn*` | Miniflux uses its error budget too fast | [slo-burn](docs/runbooks/slo-burn.md) |

### Service level objective

Every 30 seconds, blackbox-exporter requests
`https://miniflux.k8s-flightsim.internal/healthcheck`: through DNS, the
Envoy proxies of the Gateway and Miniflux to its database, with a check
of the certificate against the lab CA. The probe runs in the cluster.
kube-proxy delivers its requests to the Gateway VIP inside the cluster,
so the path from the host to the VIP (kube-vip) is not part of the
measurement. `/healthcheck` answers only while Miniflux reaches
PostgreSQL. It does not render pages or fetch feeds.

The SLO is 99.5 % successful probes over 28 days. The alerts follow the
multiwindow, multi-burn-rate pattern of the
[Google SRE Workbook](https://sre.google/workbook/alerting-on-slos/).
A fast burn of the error budget is critical, a slow burn is a warning.

### Alerts in scenarios

A scenario names the alerts its fault should raise. `just verify`
reports whether Prometheus raised them and whether they have cleared, so
each drill also tests the monitoring. See
[scenarios/README.md](scenarios/README.md).

```bash
just grafana-password                               # Grafana login, user admin
kubectl -n monitoring get prometheusrules,probes    # rules and probes of the lab
```

## Backup and recovery

### Snapshots

A snapshot saves the disks of all six VMs at one point in time. A scenario
starts from a known state, and `just reset` undoes it.

| Snapshot | Contains | Created by |
|---|---|---|
| `base` | Bare cluster: Kubernetes, kube-vip, Calico | `just up` |
| `platform` | `base` plus Argo CD, cert-manager, Envoy Gateway, Velero, local-path, CloudNativePG, Miniflux, kube-prometheus-stack | `just snapshot platform` after `just argocd` |

`just snapshot <name>` works in five steps:

1. It stops if a snapshot with that name exists on any node. Delete it
   first with `just snapshot-delete <name>`.
2. It runs `fstrim` on every node, so deleted blocks are released and do
   not end up in the snapshot.
3. It shuts down the workers, then the control plane, and waits until all
   are off. After three minutes it forces the power off. Then it stops the
   lab network.
4. It takes an internal qcow2 snapshot of each VM
   (`virsh snapshot-create-as --atomic`). The VMs are off, so the snapshot
   holds disks only, no memory, and all three etcd members share one
   consistent point in time.
5. It starts the network, the control plane, then the workers, and waits
   up to five minutes for the API server.

`just reset <name>` powers all VMs off hard, reverts their disks to the
snapshot and starts them again. All nodes and etcd are back at the
snapshot. Argo CD then syncs the GitOps repository again, so
changes merged since the snapshot come back on their own.

```bash
just snapshots                  # list
just snapshot-delete platform   # replace an outdated snapshot
just snapshot platform
just reset platform
```

Snapshots live inside the qcow2 files of the VMs. `just down` deletes them
together with the VMs.

> [!NOTE]
> libvirt cannot undefine a VM that has snapshots, and the Terraform
> provider updates a VM by undefining and redefining it. A change to the
> VM definition (CPU, memory, disk options) therefore fails while
> snapshots exist. Delete them first or rebuild the lab:
>
> ```bash
> just snapshots                  # which snapshots exist
> just snapshot-delete platform   # delete each of them
> just snapshot-delete base
> just infra                      # apply the new VM definition
> ```

To change only the memory and keep the snapshots, skip `terraform apply`. Set
`memory_mb` in `terraform/variables.tf` first, then:

```bash
just stop
for node in cp1 cp2 cp3 w1 w2 w3; do
  # Growing: setmaxmem first. Shrinking: setmem first.
  virsh -c qemu:///system setmaxmem k8s-flightsim-$node 3584M --config
  virsh -c qemu:///system setmem k8s-flightsim-$node 3584M --config
done
cd terraform
terraform state pull \
  | jq '.serial += 1 | (.resources[] | select(.type == "libvirt_domain") | .instances[].attributes.memory) = 3584' \
  | terraform state push -
terraform plan -var-file="$HOME/.config/k8s-flightsim/host.tfvars"   # must show no changes
cd ..
just start
just snapshot-delete platform
just snapshot platform
```

Terraform needs the state edit because the provider does not read the
memory back from libvirt. A revert restores the memory a snapshot was
taken with, so `platform` is taken again. `base` keeps the old memory.

### Backups

Snapshots roll back the whole lab. Backups protect what runs in the
cluster. [Velero](https://velero.io) saves the Kubernetes objects of all
namespaces and copies the contents of volumes with Kopia. The backups go to
a directory on the host, outside the cluster and outside the VM pool, so
they survive the loss of both.

| | `just snapshot` | `just backup` |
|---|---|---|
| Tool | libvirt, internal qcow2 snapshots | Velero in the cluster, Kopia for volumes |
| Saves | the complete disks of all VMs | Kubernetes objects, volume contents, etcd snapshot and cluster PKI |
| Stored in | the qcow2 files in the VM pool | `s3_backup_path` on the host or a remote, `etcd_backup_path` on the host |
| Cluster during the run | shut down | running |
| Survives `just down` | no | yes |
| Used for | resetting after an exercise | practising disaster recovery |

A reset does not touch the backup directory. Velero compares its backup
list with the storage regularly, so backups taken after a snapshot appear
again after `just reset`.

```mermaid
flowchart LR
    velero["Velero and node agent<br/>in the cluster"]
    rclone["rclone serve s3<br/>10.17.3.1:9000"]
    dir["s3_backup_path<br/>on the host or a remote"]

    velero -- "S3" --> rclone --> dir
```

Set `s3_backup_path` in `~/.config/k8s-flightsim/backup.toml`, then run
`just secrets` once more. It creates only the values that do not exist
yet, here the S3 keys and the Kopia repository password. Existing values
stay as they are and are applied to the cluster again unchanged. For
each value it prints its path and whether it existed or was created.

The S3 endpoint is rclone on the host. Velero needs it for every backup,
restore and repository maintenance. It runs only while the lab runs.
`just start`, `just up` and every snapshot or reset start it as a
transient systemd user unit, `k8s-flightsim-s3`. `just stop` and
`just down` stop it again. No unit file is written, and nothing is left
after a reboot. `just status` shows its state.

#### Backups on a remote

rclone can pass the backups on to a NAS or another
[rclone remote](https://rclone.org/overview/) instead of a local
directory. The cluster does not notice: the S3 address and the S3
credentials stay the same. Define the remote in
`~/.config/k8s-flightsim/rclone.conf`:

```ini
[nas]
type = sftp
host = nas.example
user = backup
key_file = ~/.ssh/id_backup
known_hosts_file = ~/.ssh/known_hosts
```

Select it in `backup.toml`:

```toml
s3_backup_rclone_remote = "nas"
s3_backup_path = "backup/k8s-flightsim"
```

The change takes effect after `just stop` and `just start`. Existing
backups are not moved. If the remote is missing in `rclone.conf` or not
reachable, the cluster starts without a backup target and `just start`
reports the reason. The lab never falls back to a local directory. The
etcd archives always stay in `etcd_backup_path` on the host.

Kopia encrypts the volume contents. The Kubernetes objects, Secrets
included, and the database backups are stored unencrypted. On storage you
do not control, put a [crypt remote](https://rclone.org/crypt/) in front.

#### Schedule and commands

Velero backs up all namespaces every 24 hours and keeps each backup for 7
days. The system namespaces (`kube-system`, `calico-system` and others)
and `emptyDir` volumes are skipped: Ansible rebuilds the first, the second
hold scratch data only. `just backup` uses the same settings. The interval counts from the last backup, so a backup that was due
while the lab was off runs soon after the next start. Manual backups are
kept for 30 days.

```bash
just backup                         # back up all namespaces now, asks first
just backup before-upgrade          # the same, with a name
just backups                        # list backups and the space they use
just restore before-upgrade         # restore a backup, asks first
just backup-delete before-upgrade   # delete a backup and its data, asks first
just backup-prune                   # keep only the newest completed backup, asks first
just backup-prune 3                 # keep the newest three
```

Kopia stores each block only once. Every backup after the first adds only
changed blocks, and backups share their space, so the size of a single
backup cannot be given. `just backups` shows the space of the whole
backup directory. Space of deleted backups is released by Kopia's
repository maintenance, which can take a day or more.

A restore recreates missing resources and leaves existing ones as they
are. To bring back a deleted namespace in its old state, delete it
completely first.

rclone listens on the lab bridge only and requires the S3 credentials from
`just secrets`. Some host firewalls block its port, TCP 9000. If Velero
reports its storage as unavailable, check from a node (a 403 means the
endpoint is reachable) and open the port if needed:

```bash
just ssh w1 curl -s -o /dev/null -w '%{http_code}' http://10.17.3.1:9000/

# ufw
sudo ufw allow in on virbr-fsim to 10.17.3.1 port 9000 proto tcp
# firewalld (libvirt puts its bridges in the zone "libvirt")
sudo firewall-cmd --permanent --zone=libvirt --add-port=9000/tcp
sudo firewall-cmd --reload
```

The database is not part of the Velero backup. A file copy of a running
database is not consistent, so the GitOps repository labels the pods and
volumes of the CloudNativePG cluster to be skipped. The
[Barman Cloud plugin](https://cloudnative-pg.io/plugin-barman-cloud/) of
CloudNativePG backs up the database instead. It copies every
[WAL](https://www.postgresql.org/docs/current/wal-intro.html) segment to
an S3 endpoint, bucket `cnpg`. Every six hours it takes a base backup.
Backups are kept for 7 days. `just backup` starts a base backup first,
then the Velero backup. A restore creates a new database cluster from
these backups, at any point in time within the 7 days. The runbook
[database-pitr](docs/runbooks/database-pitr.md) shows the steps and how
to verify the result.

`just backup` also saves the control plane state: an etcd snapshot and
`/etc/kubernetes/pki` (the cluster CAs and the service account key) of a
control plane node with a healthy etcd member. age encrypts the archive
before it reaches the host, to the lab key `etcd-backup-age-key` from
`just secrets` and to the recipients in `pki.toml`. `just backup` then
decrypts it with the lab key and checks that it holds the snapshot and
the CA. The archive is stored as `<name>.tar.gz.age` in
`etcd_backup_path`. That directory lies outside `s3_backup_path`,
because the cluster can read and delete everything served as S3.
Without `etcd_backup_path` or without the lab key, `just backup` skips
this part. `just backup-delete` and `just backup-prune` delete the
archive together with the Velero backup of the same name. The daily
Velero schedule does not include it. The restore is manual, see
[etcd-snapshot](docs/runbooks/etcd-snapshot.md).

The Kopia repository is encrypted with `velero-repo-password`. A rebuilt
cluster can restore the old backups only with the same password, which
`just secrets` takes from `~/.local/share/k8s-flightsim/secrets/`.

## Configuration

### Files outside the repository

Nothing host-specific or secret lives in the working tree. The lab follows
the XDG base directories: settings in `~/.config`, credentials in
`~/.local/share`.

```
~/.config/k8s-flightsim/                 settings, safe for dotfiles except rclone.conf
  host.tfvars                            pool_path, disk_cache
  pki.toml                               age recipients for the root key
  backup.toml                            s3_backup_path (served as S3), etcd_backup_path
  rclone.conf                            rclone remotes, can hold credentials, mode 600, not for dotfiles

~/.local/share/k8s-flightsim/            credentials, mode 700, never in dotfiles
  kubeconfig                             lab-viewer, reads only, mode 600
  kubeconfig-operator                    lab-operator, cluster-admin, mode 600
  secrets/                               generated credentials, mode 700
    miniflux-admin-password              mode 600
    grafana-admin-password               mode 600
    velero-s3-access-key, -secret-key    S3 credentials of Velero and rclone
    velero-repo-password                 encrypts the Kopia volume backups
    etcd-backup-age-key                  age key of the etcd archives, mode 600
    etcd-encryption-key                  encrypts Secrets in etcd, mode 600
    argocd-operator-password, -viewer-password   Argo CD accounts, with .bcrypt hashes
  pki/                                   mode 700
    root-ca.crt                          public, trusted on the host
    root-ca.key.age                      root key, encrypted with age
    intermediate-ca.crt, .key            signs server certificates in the cluster
```

| File | Created by | Overwritten |
|---|---|---|
| `conf/*.skel.*` | the repository | with every update, they only document the defaults |
| `~/.config/k8s-flightsim/host.tfvars`, `pki.toml`, `backup.toml`, `rclone.conf` | `just init`, copied from `conf/` | never, compare them with the skeletons after an update |
| `~/.local/share/k8s-flightsim/kubeconfig`, `kubeconfig-operator` | `just up` and `just kubeconfig-renew` (Ansible) | on every run, they are valid for 30 days |
| `~/.local/share/k8s-flightsim/secrets/*` | `just secrets`, random on first use | never, a rebuilt cluster gets the same credentials |
| `~/.local/share/k8s-flightsim/pki/*` | `just pki init` | never, `just pki rotate-intermediate` archives the old intermediate |

`just infra` and `just down` refuse to run without `host.tfvars`. Without
the file, Terraform would fall back to the default `pool_path` from
`terraform/variables.tf`, plan a new pool there and replace every VM.
`FLIGHTSIM_CONFIG_DIR` and `FLIGHTSIM_DATA_DIR` override both directories.
Otherwise `XDG_CONFIG_HOME` and `XDG_DATA_HOME` apply.

> [!WARNING]
> `~/.local/share/k8s-flightsim/` holds the only copy of the keys that
> encrypt the backups. Include it in the backup of the host, and keep it
> apart from `s3_backup_path` and `etcd_backup_path`.
>
> | Lost file | What cannot be restored |
> |---|---|
> | `secrets/velero-repo-password` | the volume contents in all Velero backups |
> | `secrets/etcd-backup-age-key` | the etcd archives, unless a recipient in `pki.toml` still has its identity |
> | `secrets/etcd-encryption-key` | the Secrets in etcd and in the etcd archives |
> | `pki/root-ca.key.age` or its age identity | nothing, but a new intermediate CA needs a new root CA |
>
> Never replace `etcd-encryption-key` while a cluster uses it: the API
> server could no longer read its Secrets.
>
> `just secrets` never replaces a value. To get a new one, delete that
> file and run `just secrets` again. Backups encrypted with the old value
> stay readable only with the old value, so keep a copy until they have
> expired. A new `velero-repo-password` does not match the existing Kopia
> repository in `s3_backup_path/velero/kopia`. Change it only together
> with a new, empty repository.
>
> In production these keys live in a secrets manager with its own backup,
> access control and rotation, not in files on a workstation.

#### Local settings

Local changes belong in `~/.config/k8s-flightsim/`, never in the working
tree, so `git pull` never conflicts with them.

| File | Controls |
|---|---|
| `host.tfvars` | every variable in `terraform/variables.tf`: pool path, disk cache, node sizes and count, OS image |
| `pki.toml` | age recipients and identity for the root CA key |
| `backup.toml` | the directory or remote served as S3 for backups, the directory of the etcd archives |
| `rclone.conf` | the rclone remotes that `backup.toml` can select |

Ansible settings (Kubernetes, Calico and kube-vip versions, pod and service
CIDRs) have no local override. They are the same on every host, and the
scenarios depend on them, for example the upgrade drill on the Kubernetes
version.

> [!WARNING]
> `network_cidr`, `gateway_ip` and `dns_domain` can be changed in
> `host.tfvars`, but the GitOps repository contains the gateway address,
> the backup endpoint and the domain as fixed values. Changing them breaks
> HTTPS access and backups unless the GitOps repository changes as well.

### Slow disks

etcd calls `fsync` on every write. On a slow pool disk (consumer SATA SSD,
disk encryption) leader leases expire under load, and control plane pods
restart. `disk_cache = "unsafe"` in `host.tfvars` makes QEMU acknowledge
guest flushes at once.

> [!WARNING]
> This is a deliberate trade-off for a lab. A host crash or a power loss
> can corrupt the VM disks and their snapshots, and `just rebuild` is the
> recovery. Never use it in production. Without the setting, the lab keeps
> the safe libvirt default.

## Development

```bash
just check   # Terraform fmt, validate and TFLint, ansible-lint, Nushell parse check, nu-lint
```

The same recipe runs in CI on every pull request. `main` changes only
through squash-merged pull requests, see
[`GITHUB_RELEASE_POLICY.md`](GITHUB_RELEASE_POLICY.md).

### Layout

```
conf/          Skeletons for the host settings
terraform/     libvirt: network, DNS, volumes, VMs, cloud-init, Ansible inventory
ansible/       kubeadm cluster with HA control plane, upgrade reference solution
scripts/       Nushell: snapshots, scenario runner, SSH, PKI, Secrets, checks
scenarios/     Break and verify
docs/runbooks/ Problem and solution
```

## Design

### Lab and production

The lab runs on one workstation and differs from a production cluster
in several places. The table shows where, and what production does
instead.

| Area | Lab | Production |
|---|---|---|
| Failure domain | One workstation runs all nodes, the backup target and the monitoring | Nodes spread over racks or zones, backups and monitoring in other failure domains |
| Backup target | `rclone serve s3` on the host, one copy, on the host or a remote ([why](#backup-target-outside-the-cluster)) | Object store in another cluster, region or provider, 3-2-1 with an offline or immutable copy |
| etcd backup | Only with `just backup`, stored on the host | On a schedule, stored outside the failure domain of the cluster |
| Monitoring | Prometheus, Alertmanager and ntfy in the cluster they watch ([why](#monitoring-inside-the-cluster)) | A second Prometheus or a hosted service outside receives the `Watchdog` alert and pages when it stops |
| Logs | Loki single binary, one local volume, 7 days | Object storage, replicated ingesters, retention set by policy and law |
| Availability probe | Runs in the cluster and skips the path from the host to the VIP ([SLO](#service-level-objective)) | Probes from outside, along the path users take |
| Backup keys | Generated by `just secrets`, stored in files on the workstation | In a secrets manager or a key management service, apart from the backups |
| Admission policies | Pod Security Admission only | A policy engine such as Kyverno or Gatekeeper: allowed registries, signed images, required labels |
| Resource limits | No ResourceQuota or LimitRange | ResourceQuota and LimitRange per team namespace |
| PKI root key | Encrypted with age on the workstation, no revocation ([certificates](#certificates)) | Offline in a hardware security module, key ceremony, CRL or OCSP |
| Disk cache | `disk_cache = "unsafe"` optional for slow disks ([slow disks](#slow-disks)) | Never, guest flushes reach the disk |
| Access | Client certificates, valid for 30 days: viewer for daily use, operator for writing. Argo CD accounts `operator` and `viewer` ([why](#access-with-two-kubeconfigs)) | Single sign-on with short-lived tokens, groups from the identity provider, write access granted for a limited time and logged |

### Upstream components

The cluster is built from common upstream projects instead of a
Kubernetes distribution: kubeadm, containerd, Calico for the pod network
and Envoy Gateway for the Gateway API. The runbooks therefore use the
tools of these projects directly: kubeadm, etcdctl and kubectl.

### Snapshots with the VMs off

A snapshot of running VMs would need memory images and would capture the
three etcd members at slightly different moments. With the cluster shut
down, all nodes share one consistent state.

### Backup target outside the cluster

A backup must not share a failure domain with what it protects. If the
S3 endpoint ran inside the cluster, losing the cluster would take the
backups with it, and a full restore could not be practised. The endpoint
therefore runs on the host and stores its data outside the VM pool, or
on a [remote](#backups-on-a-remote).

### Monitoring inside the cluster

In k8s-flightsim, Prometheus, Alertmanager and ntfy run on the workers
of the lab cluster, the same cluster they watch. Since this is a lab,
monitoring gets no machine of its own. The cost: if all three workers
fail, no alert reaches ntfy, and nothing reports the silence.

Prometheus keeps 7 days of metrics, at most 4 GB. local-path volumes
report no usage to the kubelet, so a full database volume shows up as a
full node disk (`NodeFilesystemSpaceFillingUp`), not as a full volume.

### A lab domain with its own CA

[`.internal`](https://en.wikipedia.org/wiki/.internal) is reserved for
private networks and is not delegated in the public DNS. One certificate
per hostname limits a leaked key to that one name. The name constraints
stop the lab CAs from signing names outside `k8s-flightsim.internal`,
although the root is trusted on the host.

## AI Disclosure

Development was assisted by AI tools (Claude, OpenCode with OpenRouter, Junie).

## License

MIT License. See [LICENSE](LICENSE) for details.
