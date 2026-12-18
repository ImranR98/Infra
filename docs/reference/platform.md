# Platform

Back to [docs index](../README.md).

`srv0` runs K3s; the non-K3s targets (`vps0`, `bigpc`, `pc`, `deck`, `rpi`) run
Docker Compose. The cluster is multi-node-capable even though the documented
target table shows one node.

## K3s on srv0

- One control plane with embedded etcd (`cluster-init: true`),
  `flannel-backend: wireguard-native`.
- `ansible/k3s-host.yml` (role `k3s_host`) installs K3s, writes the common
  server config and audit policy, starts the server, and labels the node
  `infra.local/hostpath-main=true` and `infra.local/external-exposed=true`.
- The same role applies sysctls and firewall ports/trusted CIDRs (API, etcd,
  flannel, Traefik, kubelet, VPN subnets). Optional agent installs take explicit
  `-e k3s_host_role=agent -e k3s_host_server_ip=<ip> -e k3s_host_token=<token>`.
  `k3s_host_hostpath_main` and `k3s_host_external_exposed` default to true for
  a server and false for an agent; override only when replacing the Main-data
  owner. Ansible overwrites labels but does not clear an old node's label.
  On server hosts it also installs the pinned deploy/validation tools from
  `versions.env` plus the Helm plugins and chart repositories for the deploy
  user.
- `descheduler` stays deployed for multi-node taint cleanup; with one node it is
  a no-op. `system-upgrade-controller` owns K3s upgrades through the
  `server-plan`/`agent-plan` in `templates/system-upgrade.yaml`; install the
  controller with the official release manifests in
  [Operations: deploy](operations.md#deploy).
- The admin kubeconfig is root-only; use `scripts/kubeconfig-unlock.sh`.
- API audit logging is enabled by `ansible/roles/k3s_host/files/audit-policy.yaml`: exec/attach/
  portforward are `RequestResponse`, Secrets/ConfigMaps are `Metadata` only, and
  the rest is metadata. The log is host-local at
  `/var/lib/rancher/k3s/server/logs/audit.log`, rotated by kube-apiserver
  (7 days, 7 backups, 100 MiB each); it is not shipped to Loki.
- `scripts/update-node-ip.sh` remains only for the rare node-IP/etcd maintenance path.
- etcd secrets encryption is enabled (`secrets-encryption: true`). The generated
  key lives in `/var/lib/rancher/k3s/server/cred/encryption-config.json`; it is
  covered by etcd snapshots and must travel with the server data dir when a
  second control-plane node is added.

### Multi-node

The etcd backend, `wireguard-native` flannel, join script, and descheduler are
kept so additional nodes can be added. Before adding one:

- verify etcd ports `2379/2380` and flannel ports;
- keep exactly one node with `infra.local/hostpath-main=true`;
- keep `nfs-server` and the static `hostpath` PVs on that Main-data node;
- on the new control-plane node, set `k3s_host_hostpath_main=true` only when
  replacing the Main-data owner; then remove the old node's label.

### MicroVM runtime

`targets/srv0/k3s-base/templates/kata-runtime.yaml` defines the
`kata-qemu-runtime-rs` RuntimeClass (Kata Containers, QEMU runtime-rs shim).
The runtime version is pinned by `KATA_VERSION` in `scripts/kata-runtime.sh`
and tracked by Renovate. Nodes must carry `katacontainers.io/kata-runtime=true`;
the Ansible `k3s_host` role invokes the pinned runtime helper and adds the label by
default (`k3s_host_kata_enabled` controls it). MicroVM workloads opt in by hardcoding
`runtimeClassName: kata-qemu-runtime-rs` in their pod YAML; there are no
per-app runtime-class variables.

Current microVM workloads:

- bundled app pods: `linkwarden` (app + PostgreSQL + Meilisearch), `nextcloud`
  (app + PostgreSQL), `open-webui` (app + Pipelines + Redis), `arr-stack`
  (Radarr + Sonarr + Prowlarr + Seerr + FlareSolverr);
- single-app pods: `fmd`, `freshrss`, `navidrome`, `opodsync`,
  `immich-server` (API-only worker; `immich-worker` and
  `immich-machine-learning` remain runc with the GPU), `ntfy`.

The low-priority admin dashboards (`fmd-stats`, `crowdsec-web-ui`, `headlamp`,
`grafana`) moved back to runc to reclaim VM overhead for the Immich API split.
Immich's external library uses a scheduled scan every 10 minutes with inotify
watching disabled, because NFS does not deliver inotify events reliably.

The RuntimeClass adds one VMM overhead (320Mi memory / 250m CPU) per pod.
`scripts/validate.sh` rejects privileged workloads, host devices, hostPorts,
hostNetwork/hostPID, hostPath, and `spc_t` on microVM pods.

Node setup installs the runtime automatically. To update or reinstall on a
node (needs kubectl and helm access; run with kubectl unlocked):

```bash
bash scripts/kata-runtime.sh install srv0
bash scripts/kata-runtime.sh uninstall srv0
```

A merged `KATA_VERSION` Renovate PR is inert until `install` runs on every
Kata-labelled node and the microVM workloads are restarted to pick up the new
runtime; `renovate-pr-ops` documents that deploy step. The script renders the
pinned upstream `kata-deploy` chart's per-node Job templates and runs its staged
install/cleanup actions as privileged one-shot Jobs in `kube-system` (override
with `KATA_NAMESPACE`) with `seLinuxOptions.type: spc_t`. It deliberately does not
set kata-deploy's `selinux.enabled` option, because that loads a host SELinux
policy module: no host SELinux policy, boolean, or file label is changed, and
`/opt/kata` keeps its default label. Host SELinux confines the VMM and
virtiofsd through the stock `container-selinux` policy (`container_kvm_t`);
guest SELinux is left at Kata's default (disabled), so the VM boundary is the
isolation control.

NFS caveat: virtiofsd `open()` performs host I/O with host-root credentials
even when the guest process has another UID, so a plain NFS `root_squash`
export maps those opens to `nobody` and existing non-world-writable files fail.
Writable microVM NFS therefore uses dedicated per-PVC exports over the same
host directories: `no_root_squash` for root-running apps (Linkwarden data,
Open WebUI Pipelines, Nextcloud data, Meilisearch, FreshRSS extensions) and
`root_squash,anonuid=<uid>,anongid=<gid>` for fixed-UID data (PostgreSQL 999
for Linkwarden/Nextcloud; arr media, Immich library, and read-only external
media UID 1000). The parent `/exports/apps` stays `root_squash`. Workloads that
still need hostPath, hostNetwork, host devices, or host services stay on runc:
qBittorrent (wireguard kernel module unavailable in the guest; config still on
`/exports/apps`), FileBrowser/D4TA (hostPath), Syncthing (`hostNetwork`/hostPath),
Jellyfin, the Immich GPU worker/ML, and hardware workloads. Authelia also stays
on runc because the upstream chart cannot set `runtimeClassName`; its
PostgreSQL and Redis run as extra containers in the same Authelia pod. Host
eBPF Falco sees the VMM process, not syscalls inside the guest.

## Releases and namespaces

| Release | Namespaces | Contents |
|---|---|---|
| `srv0-base` | `base`, `platform`, `edge`, `kube-system`, `system-upgrade` | namespaces, storage, security, self-managed Traefik HelmChart, cert-manager, monitoring, NFS, Renovate, VPN |
| `srv0-apps` | `apps`, `apps-privileged` | app workloads and the D4TA dependency |
| `srv0-edge` | `edge` | `edge-tls`, edge Middlewares/rate limits, IngressRoutes, ExternalName aliases |

### Namespace and PSA model

| Namespace | PSA enforce | Contents |
|---|---|---|
| `base` | `baseline` | cert-manager, Authelia, Grafana, Prometheus, Loki, ntfy, egress-proxy, Renovate |
| `apps` | `baseline` | baseline-compliant app workloads (Jellyfin, Immich, Nextcloud, Linkwarden, arr stack, ...) |
| `platform` | `privileged` | nfs-server, Falco, generic device plugin, remote-access, infra-health-exporter, CrowdSec, k8s-monitoring collectors, local-path provisioner |
| `apps-privileged` | `privileged` | D4TA, Home Assistant, FileBrowser, Frigate, Mosquitto, OpenCanary, qBittorrent, Syncthing |
| `edge` | `privileged` | Traefik DaemonSet (hostPorts) |
| `kube-system`, `system-upgrade` | `privileged` | K3s system workloads |

`platform` and `apps-privileged` are deliberate, finite workload exception
namespaces; `edge` is privileged only because Traefik needs hostPorts, and
`system-upgrade`/`kube-system` are system exceptions. New workloads that need
host namespaces, hostPath, hostPorts, added capabilities, `spc_t`, or a root init
path go in the workload exceptions; `base` and `apps` must stay baseline.
`validate.sh` checks the namespace labels.

Syncthing is the intentional `hostNetwork` app: LAN local discovery uses
broadcast/multicast, which does not cross a pod netns, and the app egress
baseline excludes the LAN. Without the node netns, peers fall back to a public
relay. It keeps the rest of the pod baseline; the accepted CNI-policy bypass is
AR-18 in [Security review](security.md#accepted-risks).

Apply `base`, then `apps`, then `edge`; delete in reverse order. `base`/`apps`
depend on the local `k3s-common` library chart; `k3s-edge` has no dependencies.
All three use `targets/srv0/k3s-*/values.yaml` plus `config/srv0/values.yaml`.
Upstream charts are installed as `helm.cattle.io/HelmChart` CRs, so the Helm
release completing is not the end of the rollout.

## NetworkPolicy model

Ingress is default-deny per workload namespace with explicit Traefik and
per-app allows; `system-upgrade` has no policies. `apps`/`apps-privileged`/
`base` default-deny egress and add baseline allows: DNS, same-namespace, the
documented cluster services/internet ranges, and app exceptions. `base` egress
is only DNS, `base` namespace, apiserver, and internet (no base→LAN or general
base→app traffic). App-to-app acceptance is decided by the destination ingress
policy.

`base/egress-proxy` is an explicit HTTP(S) forward proxy with a strict allowlist
listener (`:3128`), an arbitrary-destination listener (`:3129`, telemetry
blocked), and `EGRESS_PROXY_MODE` (`log-only` / `enforce`). See
[Network policies and egress](../deep-dives/network-policies-and-egress.md) for the complete
policy model, Squid ACLs, exceptions, `NO_PROXY` quirks, and
`scripts/egress-report.sh` usage.

## Pod security baseline

Native app workloads set `automountServiceAccountToken: false` (except Logtfy
for pod logs through the API, D4TA FL0W for pod exec/backups, and Headlamp for
the Kubernetes API), `allowPrivilegeEscalation: false`, drop `ALL` capabilities
with explicit adds, and use `RuntimeDefault` seccomp. `base`
and `apps` enforce PSA `baseline` with `audit`/`warn: restricted`; privileged
holdouts live in the exception namespaces. `validate.sh` checks the baseline on
rendered native workloads in `apps` (including rendered app-template CRs);
upstream Helm chart apps carry the same fields through their chart values and
are verified after rollout.

## Edge and routing

`srv0` runs a self-managed Traefik in the `edge` namespace (the K3s addon is
disabled; `srv0-base` installs the pinned `traefik` HelmChart CR and
`srv0-edge` owns the routing layer; run `scripts/apply-traefik-crds.sh` before
a Traefik bump). Traefik has one namespaced `Role`/`RoleBinding`, no
`ClusterRole`, and providers watch only `edge`. Listeners:

| Listener | Port | Use |
|---|---|---|
| `web` | 80 | HTTP redirect / ACME |
| `websecure` | 443 | LAN and VPN clients |
| `websecure-proxy` | 8443 | public-exposure tunnel traffic |

`targets/srv0/k3s-edge/values.yaml` (`EDGE_ROUTES`) is the only srv0 hostname
inventory. It generates the exact-SAN `edge-tls` certificate (cert-manager
HTTP-01), one `IngressRoute` per host in `edge`, and `ExternalName` Services
(`<namespace>-<name>`). Public routes attach both secure listeners; private
routes (`exposure: private`) attach only to `websecure` and get `private-access`
(`LAN_CIDR` + VPN subnet). `private: true` on a public host's path rule only
prepends `private-access`. D4TA uses `EDGE_ROUTES.data`; keep
`d4ta.ingress.enabled: false` (the chart host is only for `PUBLIC_URL`). See
[Edge routing and authentication](../deep-dives/edge-and-auth.md) for the full routing,
TLS/ACME, auth, and middleware walkthrough.

### Adding a public route

1. Deploy the workload with a Service in `apps` (or `base`).
2. Add one entry to `EDGE_ROUTES`: `exposure: public`, the `service`
   name/namespace/port, and the middlewares. Add path-specific `rules` only when
   needed.
3. If the app lives on `vps0`, add its Traefik labels under the right domain.
4. Choose auth: Authelia forward-auth, app-native auth, or private-only.
5. Run `bash scripts/validate.sh srv0` (and `vps0` if touched).
6. Deploy `srv0-edge`; the next `edge-tls` issuance covers the new SAN.

For private-only names set `exposure: private`; for a private path on a public
host set `private: true` on that rule.

## Hardware

Home Assistant's Bluetooth D-Bus access goes through the `ha-dbus-proxy`
DaemonSet in `platform`: it reads the host system bus read-only and exposes only
`org.bluez` at `/run/ha-dbus-proxy/bus`. HA mounts that filtered directory, not
the host `/run/dbus` socket.

The generic device plugin uses a static config rendered by the base chart:

| Resource | Grants |
|---|---|
| `infra.local/amd-igpu` | GPU compute for media/ML workloads |
| `infra.local/vaapi` | hardware video encode/decode |
| `infra.local/conbee` | Zigbee USB radio |

The resource names and device list are fixed in the chart; apps request them in
their values. A hardware change updates the device list in
`targets/srv0/k3s-base/templates/generic-device-plugin.yaml`.

## Resource sizing

Every container picks a tier from `infra.resources` (shared by `k3s-base` and
`k3s-apps` through the local `k3s-common` library chart). Raw `memory:`/`cpu:`
keys are rejected by `validate.sh`.

| Tier | CPU request | Memory request | Memory limit |
|---|---|---|---|
| `tiny` | 10m | 32Mi | 128Mi |
| `small` | 10m | 64Mi | 256Mi |
| `medium` | 25m | 128Mi | 512Mi |
| `large` | 50m | 256Mi | 1Gi |
| `xlarge` | 50m | 512Mi | 2Gi |
| `2xlarge` | 100m | 1Gi | 4Gi |
| `3xlarge` | 250m | 2Gi | 8Gi |

Tiers come from cadvisor history: memory request = smallest tier at or above the
7-day p50; memory limit = 4x the request (bumped a tier if below the observed
peak); CPU request = the tier value. Requests across both charts must fit the
node allocatable.

Narrow deviations stay inline beside the values: `memLimit` raises the ceiling
for a rare burst; `cpu` overrides the CPU request; `custom` is for model/cache
memory and requires explicit `memRequest` and `memLimit`. CPU limits stay off
unless the chart sets one or the workload takes untrusted input (`crowdsec`
500m, `falco` 1, `prometheus` 1, `logtfy` 1).

## Storage

| Class | Backing | Use |
|---|---|---|
| `nfs-apps` | NFS CSI, `nfs-server.base.svc.cluster.local`, share `/apps` | Default RWX app data; Postgres and observability stores |
| `local-apps` | Upstream `local-path-provisioner` chart, `~/infra_state/k3s_live_state/app-data` | SQLite and single-node workloads that need a real filesystem; RWO |
| `hostpath` | Static PV/PVC with `nodeAffinity` on `infra.local/hostpath-main` | The Main tree and other host-owned data |

Do not add other dynamic PVs or raw hostPath app data. The full storage,
ownership, snapshot, and restore walkthrough is
[Storage and backups](../deep-dives/storage-and-backups.md).

### NFS exports and ownership

The NFS server exports `/exports` (pseudo-root), `/exports/media` (read-only
media), `/exports/apps` (dynamic `nfs-apps`, `root_squash`), and dedicated
per-app exports over the same host directories: the six `no_root_squash`
exports (`nextcloud`, `meili`, `freshrss`, `remote-access`,
`linkwarden-data`, `open-webui-pipelines`) and the five mapped `root_squash`
exports (`linkwarden-db` and `nextcloud-db` with `anonuid/anongid=999`;
`arrstack-media`, `immich-library`, and read-only `immich-media` with
`anonuid/anongid=1000`). Exports are narrowed to
`LAN_CIDR` plus `10.42.0.0/16`; no wildcard client. New `nfs-apps` PVs carry
`mountPermissions: "0777"`; do not add another `no_root_squash` export without
reviewing the entrypoint and documenting it in
[Security review](security.md#accepted-risks). Every PVC carries an explicit
`auto-backup: "true"` or `"false"` label; Velero backs up only `true` volumes.
Path-level exclusions are not supported by Velero volume policies; split
rebuildable caches into separate unlabelled PVCs if they should not be copied.

## Helm

Official upstream project charts and the maintained `bjw-s/app-template` are
allowed; unmaintained or abandoned charts are not. `validate.sh` enforces the
allowlist, validates values schemas, runs Helm unit tests, renders app-template
HelmChart CRs, and runs Kyverno CLI policies. Pin
`image.repository`/`image.tag` on app-version-sensitive charts so Renovate
tracks the app, not just the chart. CRD-bearing infrastructure charts
(Kyverno/Velero/RustFS) are direct Helmfile releases under
`targets/srv0/k3s-kyverno` and `targets/srv0/k3s-backup` with committed
`Chart.lock` files; srv0 deployment is `scripts/deploy.sh`.

## Compose targets

`vps0`, `bigpc`, `pc`, `deck`, and `rpi` use Docker Compose from their own
checkout. Always pass the machine-fact `targets/<t>/compose/.env`, plus
`config/<t>/compose.env` where a `config_template` exists (`vps0`, `bigpc`;
`srv0`'s sidecar uses `config/srv0/compose.env`). `pc`, `deck`, and `rpi` have no
config env.

## Observability stack

`k8s-monitoring` (`platform`) renders Alloy ConfigMaps plus kube-state-metrics
and node-exporter; base depends on the upstream `alloy` chart twice
(`alloy-metrics`/`alloy-logs`, shared `srv0-alloy` ServiceAccount,
discovery-only ClusterRole). Prometheus and Loki store 180 days on `nfs-apps`;
Grafana (Authelia OIDC, `local-apps` PVC) evaluates Grafana-managed alerts;
`infra-health-exporter` exports app health signals. See
[Observability and alerting](../deep-dives/observability-and-alerting.md) for the full
pipeline, alert rules, ntfy, logtfy, and Falco.
