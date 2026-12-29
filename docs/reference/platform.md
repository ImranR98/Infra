# Platform reference

Contracts and lookup tables for hosts, K3s, namespaces, resources, hardware,
Helm, and Compose. For the walkthrough, read [Platform, workloads, and
apps](../guide/02-platform-workloads-and-apps.md).

## K3s on srv0

- `srv0` runs K3s with embedded etcd (`cluster-init: true`) and
  `flannel-backend: wireguard-native`. Shared server settings live in
  `targets/srv0/k3s/server-config-common.yaml`.
- Node labels: `infra.local/hostpath-main=true` (singleton Main-data node) and
  `infra.local/external-exposed=true` (edge-facing workloads).
- `scripts/k3s-server.sh` installs K3s, writes the common config, applies the
  audit policy, starts the server, adds labels, and installs Kata by default.
  `scripts/k3s-node-prep.sh` applies sysctls and firewall rules.
  `scripts/k3s-join.sh` joins a server/agent and labels it; `--hostpath-main`
  does not remove the label from an old node. `--skip-kata` opts out of Kata.
- Admin kubeconfig is root-only (`0600`); use `scripts/kubeconfig-unlock.sh`
  for a temporary user session. Never restore group/world access or a permanent
  `KUBECONFIG`.
- Audit policy: `targets/srv0/k3s/audit-policy.yaml` logs exec/attach/portforward
  at `RequestResponse`, Secrets/ConfigMaps and serviceaccounts/token at
  `Metadata`, and RBAC writes plus tokenreviews at `Request`; other requests are
  metadata. Logs are host-local under `/var/lib/rancher/k3s/server/logs/`
  (rotation configured in the server flags), not shipped to Loki.
- Secrets encryption is enabled; the key lives in
  `/var/lib/rancher/k3s/server/cred/encryption-config.json` and must be kept
  with server data/backups.
- `descheduler` stays deployed for future multi-node cleanup (no-op on one node).
  K3s upgrades are owned by system-upgrade-controller Plans in
  `chart/templates/base/cluster/system-upgrade.yaml`; install the controller
  from the official Rancher release (see [Deploy and verify](../how-to/deploy.md)).

### Multi-node

Before adding a node, verify etcd (`2379/2380`) and flannel ports, keep exactly
one `infra.local/hostpath-main=true` node, and keep `nfs-server` and static
hostpath PVs on that node. Use `k3s-join.sh --hostpath-main` only when replacing
the Main-data owner; remove the old label manually. Other Kubernetes nodes may
exist but are not in the target table.

### MicroVM runtime

- RuntimeClass `kata-qemu-runtime-rs` is defined in
  `chart/templates/base/cluster/kata-runtime.yaml`; nodes carry
  `katacontainers.io/kata-runtime=true`.
- `scripts/kata-runtime.sh install|uninstall <node>` renders/uses the pinned
  upstream `kata-deploy` stages as privileged one-shot Jobs in `kube-system`
  (`KATA_NAMESPACE` overrides) with SELinux `spc_t`. It does not load a host
  SELinux policy module or relabel host paths. A merged `KATA_VERSION` Renovate
  PR requires running `install` on each Kata-labelled node and restarting
  microVM workloads.
- The current microVM set is recorded in
  [decision 0012](../decisions/0012-kata-microvm-boundary.md) and extended by
  [decision 0025](../decisions/0025-extend-microvm-boundary-authelia-cert-manager.md)
  to cert-manager (all chart pod types) and the native Authelia Deployment
  (Authelia + PostgreSQL + Redis), and by
  [decision 0026](../decisions/0026-filebrowser-prometheus-microvms.md) to
  Prometheus and FileBrowser. Each native template declares its
  `runtimeClassName`; cert-manager and Prometheus set it through chart values. The persistent
  OpenCode sandbox is also a microVM with a read-only host config mount
  (decision 0020).
- Validation rejects privileged settings on rendered native microVM workloads;
  pods defined inside HelmChart `valuesContent` (Immich, cert-manager) are
  verified after rollout instead. Authelia's DB and Redis PVCs use local-apps
  RWO to avoid virtiofsd/NFS root-squash ownership changes.
- Host eBPF Falco cannot see guest syscalls; guest SELinux is disabled by Kata's
  default, so the VM boundary is the isolation control. Writable microVM NFS
  uses dedicated mappings because `virtiofsd` performs host opens as root; see
  [Storage reference](storage.md#nfs-exports-and-ownership).

## Releases and namespaces

There is one Helm release, `srv0`, in namespace `base`; its chart is
`targets/srv0/chart/`. Upstream charts are installed as `helm.cattle.io/HelmChart`
CRs, so an outer Helm release completing is not the end of the rollout.

| Namespace | PSA enforce | Contents |
|---|---|---|
| `base` | `baseline` | cert-manager, Authelia, Grafana, Prometheus, Loki, ntfy, egress-proxy, Renovate |
| `apps` | `baseline` | baseline-compliant app workloads |
| `platform` | `privileged` | nfs-server, Falco, generic device plugin, remote-access VPN, CrowdSec, kube-state-metrics/Alloy/Vector, local-path provisioner |
| `apps-privileged` | `privileged` | D4TA, Home Assistant, FileBrowser, Frigate, Mosquitto, OpenCanary, OpenCode sandbox, qBittorrent, Syncthing |
| `edge` | `privileged` | Traefik (hostPorts), edge TLS certificate, routes, middlewares, rate limits |
| `kube-system`, `system-upgrade` | `privileged` | system workloads and upgrade Jobs |

New workloads needing host namespaces/hostPath/hostPorts/added capabilities/
`spc_t`/root init paths belong in `platform` or `apps-privileged`, never
`base`/`apps`. Keep the stable `nfs-server.base.svc.cluster.local` alias for
existing PVs. Validation checks labels and the native pod-security baseline.

## NetworkPolicy model

Ingress is default-deny per workload namespace with explicit Traefik and
per-app allows; `system-upgrade` has no policies. `base`, `apps`,
`apps-privileged`, and `platform` default-deny egress and add only documented
allows. `base` allows only DNS, same-namespace, apiserver, and internet (no
base→LAN or general base→app). App-to-app acceptance is decided by destination
ingress policies. See [Network reference](network.md) and the
[network guide](../guide/04-network-and-egress.md).

## Pod security baseline

Native app workloads disable service-account token automount unless they call
the API (Vector in `platform`, D4TA FL0W, Headlamp), set
`allowPrivilegeEscalation: false`,
drop `ALL` capabilities with explicit adds, and use `RuntimeDefault` seccomp.
`base`/`apps` enforce PSA `baseline` with audit/warn `restricted`; exceptions
live in the named privileged namespaces. Validation checks rendered native
workloads; upstream chart pods are verified after rollout.

## Edge and routing

`srv0` uses a self-managed Traefik in namespace `edge` (K3s addon disabled).
Traefik has one namespaced Role/RoleBinding, no ClusterRole, and providers watch
only `edge`. `edge.routes` in `targets/srv0/chart/values.yaml` is the only
hostname inventory; it generates exact-SAN `edge-tls`, IngressRoutes, and
`ExternalName` aliases. See [Edge reference](edge.md) and
[Publish an app or route](../how-to/publish-an-app.md).

## Hardware

The generic device plugin exposes fixed resources: `infra.local/amd-igpu`
(GPU compute), `infra.local/vaapi` (video encode/decode),
`infra.local/conbee` (Zigbee radio), and single-instance `infra.local/kvm`
(for the on-demand Android emulator, decision 0021). The device list lives in
`chart/templates/base/cluster/generic-device-plugin.yaml`; workloads request
these names. Hardware changes update that file.

Home Assistant Bluetooth goes through the `platform` `ha-dbus-proxy` DaemonSet,
which exposes only `org.bluez` at `/run/ha-dbus-proxy/bus`; do not mount the
host `/run/dbus/system_bus_socket` in HA.

## Resource sizing

Every container picks a tier from `infra.resources` in
`chart/templates/_resources.tpl`; raw `memory:`/`cpu:` keys are rejected by
validation. HelmChart CR valuesContent uses the helper through templating;
there are no static raw-resource exceptions in `chart/values.yaml`.

| Tier | CPU request | Memory request | Memory limit |
|---|---|---|---|
| `tiny` | 10m | 32Mi | 128Mi |
| `small` | 10m | 64Mi | 256Mi |
| `medium` | 25m | 128Mi | 512Mi |
| `large` | 50m | 256Mi | 1Gi |
| `xlarge` | 50m | 512Mi | 2Gi |
| `2xlarge` | 100m | 1Gi | 4Gi |
| `3xlarge` | 250m | 2Gi | 8Gi |

Tiers derive from 25 days of cAdvisor history: memory request is the smallest
tier at or above p50; limit is 4× request (raised a tier if below observed
peak). Requests must fit node allocatable. Deviations stay inline beside values:
`memLimit` for rare bursts, `cpu` override, `custom` (with mandatory
`memRequest`/`memLimit`) for model/cache memory. CPU limits stay off unless the
chart sets one or the workload takes untrusted input (examples: CrowdSec
containers, Falco, Prometheus, Vector, descheduler).

## Storage

Storage classes: `nfs-apps` (default RWX, in-cluster NFS), `local-apps` (RWO
local disk for SQLite/POSIX), static `hostpath` PV/PVCs (Main tree and selected
host paths; one syslog PV is pinned to `external-exposed`), and static `nfs`
PV/PVC pairs for selected media. Do not add other dynamic PVs or raw hostPath
app data. See [Storage reference](storage.md).

## Helm

Official upstream project charts are allowed; unmaintained/abandoned charts are
not, and the removed `app-template` pattern is not reintroduced. Validation
enforces the chart allowlist on HelmChart CRs, OCI URLs, and Chart.yaml
dependencies. Pin app-version-sensitive chart images so Renovate tracks the app.
See [decision 0004](../decisions/0004-upstream-charts-first.md).

## Compose targets

`vps0`, `bigpc`, `pc`, and `rpi` run Docker Compose from their own checkout.
`infra-compose.service` includes machine facts (`compose/.env`) plus
`config/<TARGET>/compose.env` where a template exists (`vps0`, `bigpc`, and
srv0's sidecar uses `config/srv0/compose.env`). `pc` and `rpi` have no config
env. Compose-host Syncthing spokes are device-level services outside this repo;
`srv0` is the hub. Local file maps: [srv0 target README](../../targets/srv0/README.md)
and [vps0 Compose README](../../targets/vps0/compose/README.md).

## Observability stack

Standalone Prometheus stores metrics remote-written by Alloy; Alloy also ships
pod logs and host `sshd` journal to Loki, and scrapes kubelet/cAdvisor,
kube-state-metrics, cert-manager, Falco and D4TA FL0W. Grafana owns dashboards
and stateful alerting (no Prometheus Operator or Alertmanager); Vector handles
per-event ntfy notifications. Prometheus keeps 90 days on local-apps and Loki
180 days on `nfs-apps`; Falco/OpenCanary are separate detection systems. See
[Observability reference](observability.md),
[decision 0024](../decisions/0024-grafana-native-observability-stack.md), and
[decision 0022](../decisions/0022-vector-log-notifications.md).
