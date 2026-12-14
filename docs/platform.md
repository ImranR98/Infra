# Platform

`srv0` runs K3s; the documented non-K3s targets run Docker Compose. The cluster is
deliberately multi-node-capable: other Kubernetes nodes may exist but are not shown in
the target table.

## K3s on srv0

- One control plane, embedded etcd (`cluster-init: true`), `flannel-backend:
  wireguard-native`.
- `scripts/k3s-server.sh` installs K3s, writes the server config, starts it, and sets
  the node labels `infra.local/hostpath-main=true` and
  `infra.local/external-exposed=true`.
- `scripts/k3s-node-prep.sh` applies sysctls and the firewall ports/trusted CIDRs
  (API, etcd, flannel, Traefik, kubelet, VPN subnets).
- `scripts/k3s-join.sh` adds a server or agent. `--hostpath-main` moves the Main-data
  label to a replacement node; that label is a singleton.
- `descheduler` stays deployed for multi-node taint cleanup; with a single node it is
  effectively a no-op. `system-upgrade-controller` owns K3s upgrades through the
  `server-plan`/`agent-plan` in `templates/system-upgrade.yaml`; the controller is
  installed with the raw `kubectl apply` commands for the pinned official Rancher
  release in [Operations](operations.md#deploy).
- The admin kubeconfig is root-only; use `scripts/kubeconfig-unlock.sh`.
- API audit logging is enabled through `scripts/k3s-audit-policy.yaml`:
  exec/attach/portforward are `RequestResponse`, Secrets and ConfigMaps are
  `Metadata` only (bodies are never logged), and the rest is metadata. The log
  is host-local at `/var/lib/rancher/k3s/server/logs/audit.log`, rotated by
  kube-apiserver (7 days, 7 backups, 100 MiB each). It is not shipped to Loki.
- etcd secrets encryption is enabled (`secrets-encryption: true`). The generated
  key lives in `/var/lib/rancher/k3s/server/cred/encryption-config.json`, so it
  is covered by etcd snapshots and must travel with the server data dir when a
  second control-plane node is added.

### Multi-node

The etcd backend, `wireguard-native` flannel, join script, and descheduler are kept
specifically so additional nodes can be added. Before adding one, check:

- the new node reaches etcd ports `2379/2380` and flannel ports;
- exactly one node carries `infra.local/hostpath-main=true`;
- the `nfs-server` and the static `hostpath` PVs stay on that Main-data node;
- `k3s-join.sh --hostpath-main` is used only when replacing the Main-data owner.

## Releases and namespaces

| Release | Namespaces | Contents |
|---|---|---|
| `srv0-base` | `base`, `platform`, `edge`, `kube-system` | namespaces, storage, security, self-managed Traefik HelmChart, cert-manager, monitoring, NFS, Renovate, VPN |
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
host namespaces, hostPath, hostPorts, added capabilities, `spc_t`, or a root
init path go in the workload exceptions; `base` and `apps` must stay baseline.
`validate.sh` checks the namespace labels. The app egress rules themselves are
reviewed with the NetworkPolicies in `k3s-base`/`k3s-apps`.

Syncthing is the intentional `hostNetwork` app: LAN local discovery uses
broadcast/multicast, which does not cross a pod netns, and the app egress
baseline excludes the LAN. Without the node netns, peers fall back to a public
relay. It keeps the rest of the pod baseline; the accepted CNI-policy bypass is
AR-18 in [Security review](security-review.md#owner-accepted-risks-do-not-re-flag-without-a-trigger).

`srv0-base` creates the `edge` namespace and the Traefik workload; `srv0-edge`
owns the routing layer and must not create the namespace.

Apply `base`, then `apps`, then `edge`; delete in reverse order. `base`/`apps`
depend on the local `k3s-common` library chart; `k3s-edge` has no dependencies.
All three use `targets/srv0/k3s-*/values.yaml` plus `config/srv0/values.yaml`.
Upstream charts are installed as `helm.cattle.io/HelmChart` CRs, so the Helm
release completing is not the end of the rollout.

## NetworkPolicy model

Ingress is default-deny per namespace, with Traefik ingress plus per-app allows.
App egress allows DNS, internet, same-namespace, apiserver and `base/ntfy`; app-to-app
acceptance is decided by the destination ingress policy. Base egress allows DNS,
same-namespace, internet, apiserver, kubelet metrics, Alloy→app metrics and app
health probes; it does not allow base→LAN or general base→app traffic.

### Egress proxy

`base/egress-proxy` is an explicit HTTP(S) forward proxy. It does not intercept TLS:
Squid sees the CONNECT host, not plaintext. It has two listeners:

- **`:3128` strict** — a shared baseline plus the known media/metadata domains an
  app needs.
- **`:3129` broad** — arbitrary HTTP/HTTPS for apps that fetch user-supplied
  links, feeds, indexers, integrations, or model endpoints.

`NO_PROXY` covers cluster services, pod/service CIDRs, and the LAN; public
`*.<SERVICES_DOMAIN>` hosts are intentionally **not** bypassed, so they are
proxied and logged like any other destination. The strict listener allows the home
domain for OIDC/internal app calls.

Both listeners deny telemetry and analytics endpoints. In `enforce` mode only
pods labeled `egress-proxy: "true"` lose direct internet; unlabelled apps keep
direct egress. Apps that fetch arbitrary content use `:3129`; apps whose client
cannot use the proxy stay direct. Node apps use `NODE_USE_ENV_PROXY=1` so
fetch/undici honors the env. A workload with its own SSRF-safe fetch path is
listed as a direct exception in the proxy values; hostNetwork apps and the
honeypot stay direct because they cannot resolve or must not use the proxy.

`EGRESS_PROXY_MODE` in `targets/srv0/k3s-base/values.yaml` selects `log-only` or
`enforce`. Use `bash scripts/egress-report.sh 24h` to map proxy client IPs to pods
and collapse destinations to domains.

## Pod security baseline

Native app workloads set `automountServiceAccountToken: false` (except Logtfy, which
reads pod logs through the API), `allowPrivilegeEscalation: false`, drop `ALL`
capabilities with explicit adds, and use `RuntimeDefault` seccomp. `base` and
`apps` enforce PSA `baseline` with `audit`/`warn: restricted`; the privileged
holdouts are isolated in `platform`/`apps-privileged`/`edge`/`system-upgrade`
(see above). `validate.sh`
checks the baseline on the rendered native app workloads. Helm chart apps carry the
same fields through their chart values.

## Edge and routing

- The k3s Traefik addon is disabled (`disable: [traefik]`). `srv0-base` installs
  the pinned `traefik` HelmChart CR into `edge`; the upstream chart's `crds/`
  installs the CRDs on first install, and `scripts/apply-traefik-crds.sh`
  applies the pinned chart's CRDs on upgrades. The repo keeps no CRD copy.
- Traefik runs in `edge` as a DaemonSet with hostPorts and no Service. It has one
  namespaced `Role`/`RoleBinding`; no `ClusterRole`. The CRD and Ingress providers
  watch only `edge`, with `disableClusterScopeResources` and
  `allowExternalNameServices`.
- The routing layer is the `srv0-edge` release: Traefik `IngressRoute`s plus one
  shared `EDGE_ROUTES` map in `k3s-edge/values.yaml`. The map generates the `edge-tls`
  SANs, routes, and `edge` ExternalName aliases for the real `base`/`apps`
  Services. Gateway API is not used on srv0. See [Public edge](public-edge.md).
- cert-manager issues the shared `edge-tls` certificate from `edge-certs.yaml`;
  the HTTP-01 solver Ingress is in `edge`, served by the namespaced Ingress
  provider.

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
their values. There is no `GPU_PROFILE` matrix and no runtime sysfs discovery; a
hardware change updates the device list in
`targets/srv0/k3s-base/templates/generic-device-plugin.yaml`.

## Resource sizing

Every container picks a tier from `infra.resources` (shared by `k3s-base` and
`k3s-apps` through the local `k3s-common` library chart). Raw `memory:`/`cpu:` keys
are rejected by `validate.sh`.

| Tier | CPU request | Memory request | Memory limit |
|---|---|---|---|
| `tiny` | 10m | 32Mi | 128Mi |
| `small` | 10m | 64Mi | 256Mi |
| `medium` | 25m | 128Mi | 512Mi |
| `large` | 50m | 256Mi | 1Gi |
| `xlarge` | 50m | 512Mi | 2Gi |
| `2xlarge` | 100m | 1Gi | 4Gi |
| `3xlarge` | 250m | 2Gi | 8Gi |

The tiers come from cadvisor history: memory request = smallest tier at or above the
7-day p50; memory limit = 4x the request (bumped a tier if below the observed peak);
CPU request = the tier value. Requests across both charts must fit the node
allocatable.

A few narrow deviations are kept inline beside the values:

- `memLimit` raises the ceiling for a rare real burst; the request stays on the tier.
- `cpu` overrides the CPU request when CPU and memory disagree.
- `custom` is for model/cache memory and requires explicit `memRequest` and
  `memLimit`.

CPU limits stay off unless the chart sets one or the workload takes untrusted input
(`crowdsec` 500m, `falco` 1, `prometheus` 1, `logtfy` 1).

## Storage

Three storage paths:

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
  `/exports/remote-access` — dedicated `no_root_squash` exports for the app
  entrypoints that still run as root over the same host directories

The static `hostpath` claims cover the Main tree, media, and host-owned app data.
Do not add other dynamic PVs; don't replace host-path app data with a raw
`hostPath` mount. The exact claims are in
`targets/srv0/k3s-base/templates/host-volumes.yaml`.

### NFS exports and ownership

The exports are narrowed to `LAN_CIDR` plus the pod CIDR (`10.42.0.0/16`); there is
no wildcard client. The pod CIDR entry covers CNI-sourced mounts; the CSI node is
hostNetwork and normally sources from the node LAN address.

`/exports/apps` uses `root_squash`. The four dedicated exports above are narrow
`no_root_squash` exceptions for app entrypoints that still chown/write their data
as root (Nextcloud, Meilisearch, FreshRSS, and the remote-access VPN keys). The
NFS PVs were rebuilt without `mountPermissions`, `fsGroup` was removed from the
NFS-backed pods, Immich PostgreSQL runs as UID 999, and D4TA's HOME is a
`local-apps` claim.

New `nfs-apps` PVs carry `mountPermissions: "0777"`. The provisioner-created claim
root is owned by the squashed root (`nobody`), so the node driver's chmod is done
by the owner and succeeds; a fresh claim is writable without a manual pre-create
step. Existing PVs were rebuilt without `mountPermissions` and keep their current
ownership/modes, so the StorageClass change only affects new claims. Do not add
another `no_root_squash` export without reviewing the entrypoint and documenting
it in [Security review](security-review.md).

PVCs labelled `auto-backup: "true"` are copied by the backup task. Use
`backup.infra/exclude` for rebuildable caches. Media, recordings, and other
replaceable bulk data are deliberately not labelled.

See `targets/srv0/k3s-base/templates/nfs-server.yaml`, `local-apps.yaml`, and
`host-volumes.yaml`.

## Helm

Official upstream project charts and the maintained `bjw-s/app-template` are
allowed; unmaintained or abandoned charts are not. `validate.sh` enforces the
allowlist and renders app-template HelmChart CRs so the pod-security checks still
apply.
Pin `image.repository`/`image.tag` on app-version-sensitive charts so Renovate tracks
the app, not just the chart.

## Compose targets

`vps0`, `bigpc`, `pc`, `deck`, and `rpi` use Docker Compose from their own checkout.
Always pass the machine-fact `targets/<t>/compose/.env`, plus
`config/<t>/compose.env` where a `config_template` exists (`vps0`, `bigpc`; `srv0`'s
sidecar uses `config/srv0/compose.env`). `pc`, `deck`, and `rpi` have no config env.
