# Platform, workloads, and apps

**Goal of this chapter:** understand what runs on `srv0` and the satellites,
how workloads are isolated and sized, and which app-specific contracts matter.
**Time:** about 7 minutes.

## K3s on `srv0`

`srv0` is a single-node K3s control plane with embedded etcd, kept
multi-node-capable through `wireguard-native` flannel, the join script, and the
descheduler (a no-op on one node). `scripts/k3s-server.sh` installs K3s, writes
the shared server config, applies the audit policy, and labels the node
`infra.local/hostpath-main=true` and `infra.local/external-exposed=true`.
`scripts/k3s-node-prep.sh` applies sysctls and firewall rules. `scripts/k3s-join.sh`
adds servers/agents; `--hostpath-main` labels a replacement Main-data node but
does not remove the old label, so remove that manually.

Key cluster facts:

- The admin kubeconfig stays root-only; use the unlock script for a temporary
  dev session.
- API audit logging records exec/attach/portforward with response bodies,
  Secrets/ConfigMaps as metadata, and RBAC/token reviews at request level. The
  log is host-local under `/var/lib/rancher/k3s/server/logs/` and is not
  shipped to Loki.
- etcd secrets encryption is enabled; the key lives in
  `/var/lib/rancher/k3s/server/cred/encryption-config.json` and must travel with
  server backups/data.
- The system-upgrade-controller (SUC) owns K3s upgrades through the
  `server-plan`/`agent-plan` in the chart.

### MicroVM runtime

Selected user-facing apps run in Kata Containers microVMs through the
`kata-qemu-runtime-rs` RuntimeClass. The runtime is installed and labelled by
default by the K3s scripts (`--skip-kata` opts out), pinned by `KATA_VERSION` in
`scripts/kata-runtime.sh`, and tracked by Renovate. A merged version bump is
inert until `kata-runtime.sh install` runs on every Kata-labelled node and the
microVM workloads restart.

MicroVM pods are the bundled suites (`linkwarden`, `nextcloud`, `open-webui`,
`arr-stack`) and selected single apps (`fmd`, `freshrss`, `navidrome`,
`opodsync`, `tvtrack`, the Immich API server, `ntfy`). HostPath, hostNetwork,
host-device/GPU, and host-service workloads stay on runc: Jellyfin, the Immich
GPU worker/ML, qBittorrent, FileBrowser/D4TA, Syncthing, Authelia, and hardware
workloads.

Tradeoffs you should know:

- Host eBPF Falco sees the VMM process, not syscalls inside the guest; guest
  SELinux is disabled, so the VM boundary is the isolation control.
- Kata's `virtiofsd` opens shared paths with host-root credentials. Writable
  microVM NFS therefore uses dedicated per-PVC exports rather than the shared
  `/exports/apps` `root_squash` export; see [Storage and backups](03-storage-and-backups.md).
- Validation checks native microVM pods for forbidden privileged settings;
  workloads whose pods come from a HelmChart's inline values (Immich) are
  verified after rollout, not by that rendered-manifest check.

The installer uses privileged one-shot Jobs with SELinux type `spc_t` to run
kata-deploy stages; it deliberately does not load a host SELinux policy module
or relabel host paths.

## Namespaces and Pod Security Admission

| Namespace | PSA enforce | What lives there |
|---|---|---|
| `base` | `baseline` | cert-manager, Authelia, Grafana, Prometheus, Loki, ntfy, egress-proxy, Renovate |
| `apps` | `baseline` | baseline-compliant app workloads |
| `platform` | `privileged` | NFS server, Falco, device plugin, remote-access VPN, health exporter, CrowdSec, Alloy/observability collectors, local-path provisioner |
| `apps-privileged` | `privileged` | D4TA, Home Assistant, FileBrowser, Frigate, Mosquitto, OpenCanary, qBittorrent, Syncthing |
| `edge` | `privileged` | Traefik (hostPorts) and edge routing/certificate resources |
| `kube-system`, `system-upgrade` | `privileged` | system workloads and upgrade jobs |

`platform` and `apps-privileged` are the finite workload-exception namespaces;
`edge` is privileged only because Traefik needs hostPorts. New workloads that
need host namespaces, hostPath, hostPorts, added capabilities, `spc_t`, or a
root init path go in an exception namespace, never back into `base`/`apps`.
Syncthing is the intentional `hostNetwork` app (LAN discovery); see the
accepted-risk register.

Native app pods keep the security baseline: no ServiceAccount token unless the
app calls the API (Logtfy, D4TA FL0W, Headlamp), `allowPrivilegeEscalation:
false`, drop `ALL` capabilities with explicit adds, and `RuntimeDefault`
seccomp. `validate.sh` checks native workloads; upstream chart apps are
verified after rollout.

## Resources, hardware, and Helm

Every container picks a memory/CPU tier from `infra.resources`
(`chart/templates/_resources.tpl`). Raw `memory:`/`cpu:` keys are rejected by
validation except for the two upstream Alloy subchart blocks, whose values
cannot call the helper. Tiers run from `tiny` to `3xlarge`; see the
[resource sizing table](../reference/platform.md#resource-sizing). CPU limits
stay off unless the chart sets one or the workload takes untrusted input.

Hardware is granted through the generic device plugin with fixed resource
names: `infra.local/amd-igpu`, `infra.local/vaapi`, and `infra.local/conbee`.
Home Assistant reaches Bluetooth through the `ha-dbus-proxy` DaemonSet, which
exposes only `org.bluez`, not the host D-Bus socket.

Upstream project charts are preferred over custom manifests, and the removed
`app-template` pattern is not reintroduced. Charts are installed through pinned
`HelmChart` CRs so Renovate tracks versions; app-version-sensitive chart
images are pinned explicitly. Some choices stay custom for least privilege or
maintenance reasons; see [decision 0004](../decisions/0004-upstream-charts-first.md).

## Compose targets

`vps0`, `bigpc`, `pc`, and `rpi` run Docker Compose from their own checkout.
The remaining stack is started by `infra-compose.service`, installed by
`scripts/prereqs.sh`. The unit includes the target's `compose/.env` machine
facts plus `config/<TARGET>/compose.env` where present. `pc` and `rpi` have no
config env; Compose-host Syncthing spokes are device-level services outside
this repo.

## Apps and special contracts

Apps are the changing layer above the platform. The chart and Compose files are
authoritative for what is deployed; see [Apps reference](../reference/apps.md)
for details.

- **Adding an app:** prefer an upstream chart or native manifest, keep secrets
  in an outer Secret, choose an `infra.resources` tier, add NetworkPolicies and
  pod-security fields, pick an egress mode, label persistent state
  `auto-backup: "true"`, add an `edge.routes` entry, then validate/deploy. Full
  steps: [Add an app](../how-to/add-an-app.md).
- **Nextcloud OIDC:** uses Authelia as OIDC provider through `user_oidc`; it is
  not a forward-auth route. A chart seed hook installs/updates the app, sets the
  provider, maps Authelia `admins` to Nextcloud `admin`, and preserves a
  local-admin break-glass path. `nextcloud.adminUser` must match an Authelia
  username. Do not configure the provider in the UI.
- **D4TA suite:** one suite, one chart, one host (`data.<SERVICES_DOMAIN>`) and
  one private config checkout. Its route comes from `edge.routes.data`; keep
  `d4ta.ingress.enabled: false`. Proxy modes are strict for `home`, `dscpln`,
  and `watxt`, broad for `flow` (arbitrary user URLs), and direct for `tags`
  because TAG5's web-push client ignores `NODE_USE_ENV_PROXY`. See
  [decision 0010](../decisions/0010-d4ta-single-suite-and-proxy-modes.md).
- **Immich and Open WebUI contracts:** Immich has a seed hook for its admin
  user and OIDC setup; Open WebUI maps Authelia groups into app roles via
  `openWebUi.allowedRoles`/`adminRoles`. Details live in
  [Apps reference](../reference/apps.md).
- **Frigate:** the GPU/ONNX detector model is fetched and SHA-256 verified by an
  init container; machine-specific cameras and go2rtc streams live in
  `frigate.additionalConfig` in config. The generic device plugin grants the
  AMD GPU nodes Frigate requests.

### Why it is built this way

- **Kata for selected apps:** user-facing apps get a VM boundary, while
  GPU/host-dependent workloads stay on runc rather than weakening the boundary.
  See [decision 0012](../decisions/0012-kata-microvm-boundary.md).
- **Exception namespaces are finite:** privileged workloads are collected in
  named namespaces so `base`/`apps` can stay at baseline; validation prevents
  drift.
- **D4TA stays one suite:** splitting modules would multiply hosts, auth
  routes, and deployment names without a real ownership boundary. See
  [decision 0010](../decisions/0010-d4ta-single-suite-and-proxy-modes.md).
- **Upstream charts first:** keeps maintenance on upstream projects, with
  documented exceptions where least-privilege or image maintenance wins. See
  [decision 0004](../decisions/0004-upstream-charts-first.md).

---

**Previous:** [Repo, config, and deploy](01-repo-config-and-deploy.md) · **Next:** [Storage and backups](03-storage-and-backups.md)
