# Platform

`srv0` runs K3s; the non-K3s targets (`vps0`, `bigpc`, `pc`, `deck`, `rpi`) run
Docker Compose. The cluster is multi-node-capable even though the documented
target table shows one node.

## K3s on srv0

- One control plane with embedded etcd (`cluster-init: true`),
  `flannel-backend: wireguard-native`.
- `scripts/k3s-server.sh` installs K3s, writes the common server config, applies
  the audit policy, starts the server, and labels the node
  `infra.local/hostpath-main=true` and `infra.local/external-exposed=true`.
- `scripts/k3s-node-prep.sh` applies sysctls and firewall ports/trusted CIDRs
  (API, etcd, flannel, Traefik, kubelet, VPN subnets).
- `scripts/k3s-join.sh` adds a server or agent. `--hostpath-main` moves the
  Main-data label to a replacement node; that label is a singleton.
- `descheduler` stays deployed for multi-node taint cleanup; with one node it is
  a no-op. `system-upgrade-controller` owns K3s upgrades through the
  `server-plan`/`agent-plan` in `templates/system-upgrade.yaml`; install the
  controller with the official release manifests in
  [Operations: deploy](operations.md#deploy).
- The admin kubeconfig is root-only; use `scripts/kubeconfig-unlock.sh`.
- API audit logging is enabled by `scripts/k3s-audit-policy.yaml`: exec/attach/
  portforward are `RequestResponse`, Secrets/ConfigMaps are `Metadata` only, and
  the rest is metadata. The log is host-local at
  `/var/lib/rancher/k3s/server/logs/audit.log`, rotated by kube-apiserver
  (7 days, 7 backups, 100 MiB each); it is not shipped to Loki.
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
- use `k3s-join.sh --hostpath-main` only when replacing the Main-data owner.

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

Ingress is default-deny per namespace, with Traefik ingress plus per-app allows.
App egress allows DNS, internet, same-namespace, apiserver and `base/ntfy`;
app-to-app acceptance is decided by the destination ingress policy. Base egress
allows DNS, same-namespace, internet, apiserver, kubelet metrics, Alloy→app
metrics and app health probes; it does not allow base→LAN or general base→app
traffic.

### Egress proxy

`base/egress-proxy` is an explicit HTTP(S) forward proxy. It does not intercept
TLS: Squid sees the CONNECT host, not plaintext. It has two listeners:

- **`:3128` strict** — a shared baseline plus known media/metadata domains.
- **`:3129` broad** — arbitrary HTTP/HTTPS for apps that fetch user-supplied
  links, feeds, indexers, integrations, or model endpoints.

`NO_PROXY` covers cluster services, pod/service CIDRs, and the LAN; public
`*.<SERVICES_DOMAIN>` hosts are intentionally not bypassed. Both listeners deny
telemetry and analytics endpoints. In `enforce` mode only pods labeled
`egress-proxy: "true"` lose direct internet; unlabelled apps keep direct egress.
Node apps use `NODE_USE_ENV_PROXY=1` so fetch/undici honors the env. A workload
with its own SSRF-safe fetch path is listed as a direct exception; hostNetwork
apps and the honeypot stay direct.

`EGRESS_PROXY_MODE` in `targets/srv0/k3s-base/values.yaml` selects `log-only` or
`enforce`. Use `bash scripts/egress-report.sh 24h` to map proxy clients to pods
and collapse destinations to domains.

## Pod security baseline

Native app workloads set `automountServiceAccountToken: false` (except Logtfy,
which reads pod logs through the API), `allowPrivilegeEscalation: false`, drop
`ALL` capabilities with explicit adds, and use `RuntimeDefault` seccomp. `base`
and `apps` enforce PSA `baseline` with `audit`/`warn: restricted`; privileged
holdouts live in the exception namespaces. `validate.sh` checks the baseline on
rendered native app workloads. Helm chart apps carry the same fields through
their chart values.

## Edge and routing

### Listeners

`srv0` runs a self-managed Traefik in the `edge` namespace:

| Listener | Port | Use |
|---|---|---|
| `web` | 80 | HTTP redirect / ACME |
| `websecure` | 443 | LAN and VPN clients |
| `websecure-proxy` | 8443 | public-exposure tunnel only |

The k3s Traefik addon is disabled. `srv0-base` installs the pinned `traefik`
HelmChart CR into `edge`; `srv0-edge` owns the routing layer. The upstream
chart's `crds/` installs the CRDs on first install, and
`scripts/apply-traefik-crds.sh` re-renders the pinned chart and applies its CRDs
server-side on upgrades. The repo keeps no CRD copy.

Traefik has one namespaced `Role`/`RoleBinding`; no `ClusterRole` and no
base/apps Secret access. The CRD and Ingress providers watch only `edge`, with
`disableClusterScopeResources` and `allowExternalNameServices`.

### Route map

`targets/srv0/k3s-edge/values.yaml` contains the only hostname inventory:

```yaml
EDGE_ROUTES:
  tv:
    exposure: public
    service: {name: jellyfin, namespace: apps, port: 8096}
    middlewares: [crowdsec-bouncer, jellyfin-ratelimit]
```

The generator produces:

- the `edge-tls` SANs from the map keys;
- one `IngressRoute` per host in `edge`;
- one `ExternalName` Service per upstream (`<namespace>-<name>`) in `edge`,
  keeping the real workload Services in `base`/`apps`.

`edge-tls` is one exact-SAN certificate attached through each IngressRoute to
both secure listeners. There are no wildcards or per-app certificates. Private
whole-app routes (`exposure: private`) attach only to `websecure` and carry
`private-access` (`ipAllowList` for `LAN_CIDR` + the VPN subnet). Public routes
attach both listeners. `api@internal` is special-cased for the Traefik
dashboard. The D4TA route comes from
`EDGE_ROUTES.data`; `d4ta.ingress.enabled` stays false, and `d4ta.ingress.host`
remains only for the suite's `PUBLIC_URL`.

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

The NFS server exports:

- `/exports` — NFSv4 pseudo-root
- `/exports/media` — read-only `Main/Media`, used as `/media/Music`, `/media/TV`,
  `/media/YouTube`
- `/exports/apps` — dynamic `nfs-apps` volumes, `root_squash`
- `/exports/nextcloud`, `/exports/meili`, `/exports/freshrss`,
  `/exports/remote-access` — dedicated `no_root_squash` exports for root
  entrypoints over the same host directories

The static `hostpath` claims cover the Main tree, media, and host-owned app data.
Do not add other dynamic PVs or raw hostPath app data. Exact claims live in
`targets/srv0/k3s-base/templates/host-volumes.yaml`.

### NFS exports and ownership

Exports are narrowed to `LAN_CIDR` plus the pod CIDR (`10.42.0.0/16`); there is
no wildcard client. `/exports/apps` uses `root_squash`. The four dedicated
exports above are narrow `no_root_squash` exceptions for entrypoints that still
chown/write as root. New `nfs-apps` PVs carry `mountPermissions: "0777"`; the
provisioner-created claim root is owned by the squashed root so the node driver's
chmod succeeds. Existing PVs predate that change and are unaffected. Do not add
another `no_root_squash` export without reviewing the entrypoint and documenting
it in [Security review](security.md#accepted-risks).

PVCs labelled `auto-backup: "true"` are copied by the backup task. Use
`backup.infra/exclude` for rebuildable caches. Media, recordings, and other
replaceable bulk data are deliberately not labelled.

## Helm

Official upstream project charts and the maintained `bjw-s/app-template` are
allowed; unmaintained or abandoned charts are not. `validate.sh` enforces the
allowlist and renders app-template HelmChart CRs so pod-security checks still
apply. Pin `image.repository`/`image.tag` on app-version-sensitive charts so
Renovate tracks the app, not just the chart.

## Compose targets

`vps0`, `bigpc`, `pc`, `deck`, and `rpi` use Docker Compose from their own
checkout. Always pass the machine-fact `targets/<t>/compose/.env`, plus
`config/<t>/compose.env` where a `config_template` exists (`vps0`, `bigpc`;
`srv0`'s sidecar uses `config/srv0/compose.env`). `pc`, `deck`, and `rpi` have no
config env.

## Observability stack

- **k8s-monitoring** (`platform`) renders the Alloy ConfigMaps plus
  kube-state-metrics and node-exporter. The Alloy operator is disabled; the base
  chart depends on the upstream `alloy` chart twice (`alloy-metrics` and
  `alloy-logs` aliases) with a shared `srv0-alloy` ServiceAccount and a
  discovery-only ClusterRole. Alloy scrapes cluster/host metrics and tails pod
  logs from each node's `/var/log`; the config-reloader sidecar reloads after a
  config change.
- **Prometheus** is a single Deployment with a 200Gi `nfs-apps` PVC and 180-day
  retention; Alloy remote-writes to it.
- **Loki** runs in SingleBinary mode on `nfs-apps` with 180-day retention; Alloy
  ships pod logs to it.
- **Grafana** runs on a 5Gi `local-apps` PVC, uses Authelia OIDC, and provisions
  the dotdc Kubernetes dashboards, the Loki Kubernetes logs dashboard, the Falco
  drill-down dashboard, and Grafana-managed alert rules.
- **infra-health-exporter** exports app health signals used by dashboards and
  alerts.

Alerting and dashboard operations live in
[Operations: observability](operations.md#observability-and-alerting).
