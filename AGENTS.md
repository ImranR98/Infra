# AGENTS.md

Infra is the infrastructure-as-code repo for a multi-machine homelab. Everything a
target needs lives in `targets/<t>/`; shared logic sits in `scripts/`; secrets live in
the gitignored `config/`. There is no build step. `docs/` is the handbook; this file is
the rulebook.

Targets, request paths, and design goals: `docs/architecture.md`.

## Read first

- `docs/architecture.md` — targets and request paths
- `docs/platform.md` — K3s, storage, hardware, multi-node
- `docs/operations.md` — deploy, updates, backups, maintenance
- `docs/configuration.md` — config, secrets, host facts
- `docs/decisions.md` — invariants and tradeoffs
- `docs/security-review.md` — owner-accepted risks and reviewed limitations;
  do not re-open without the stated re-review trigger

## Hard rules

- **Provision nodes only via `scripts/k3s-server.sh`/`k3s-join.sh`** — no raw
  installers or ad-hoc joins. See `docs/platform.md`.
- **Get kubeconfig access through `scripts/kubeconfig-unlock.sh`** — the admin
  kubeconfig stays root-only (0600). Never restore group/world access or a permanent
  `KUBECONFIG`.
- **Leave `~/infra_state/` alone** — it holds `compose_live_state/` and
  `k3s_live_state/`.
- **Keep secrets out of git** — `config/`, `compose.private.yaml`, and
  `targets/*/compose/.env` are ignored. See `docs/configuration.md`.
- **Never put secret values in HelmChart `valuesContent`** — HelmChart CRs are
  readable as ordinary resources. Create a Secret in the outer chart and use
  `valueFrom.secretKeyRef`; app-template `secrets` values are for non-sensitive
  chart data only.
- **New components need NetworkPolicies and `infra.resources` tiers** — raw
  `memory:`/`cpu:` keys are rejected by `validate.sh`. Native app workloads also keep
  the security baseline (no token automount unless the API is used,
  `allowPrivilegeEscalation: false`, drop `ALL`, `RuntimeDefault` seccomp); validation
  fails on regressions.
- **Storage**: `nfs-apps` is the default RWX class, `local-apps` is the RWO local
  twin, and the static `hostpath` PV/PVCs pin the Main tree. Don't add other dynamic
  PVs or raw hostPath app data. Keep the NFS exports narrow (LAN + pod CIDR; never
  `*`). `/exports/apps` uses `root_squash`; the only `no_root_squash`
  exceptions are the dedicated `nextcloud`, `meili`, `freshrss` and
  `remote-access` exports for entrypoints that still run as root. New
  `nfs-apps` PVs use `mountPermissions: "0777"`; the fresh claim root is owned by
  the squashed root, so the node driver's chmod succeeds without pre-creating it.
  Existing PVs have no `mountPermissions` and are unaffected. Don't add another
  exception without review. See
  `docs/platform.md#nfs-exports-and-ownership` and `docs/security-review.md` (AR-8).
- **Hardware**: use `infra.local/amd-igpu`, `infra.local/vaapi`, or
  `infra.local/conbee`; workloads are fixed to the current AMD/VAAPI/ConBee board.
  The device list is static in the base chart; no generic Intel/dGPU resources are
  advertised. Home Assistant's Bluetooth D-Bus access is the `platform`
  `ha-dbus-proxy` DaemonSet (only `org.bluez`); don't mount the host
  `/run/dbus/system_bus_socket` in HA. See `docs/platform.md#hardware`.
- **Renovate**: app repos extend `renovate-preset.json`; non-major app PRs auto-merge
  after `test`, majors wait on the Dependency Dashboard. Infra PRs are never
  auto-merged. Never hand-pin an app digest. See `docs/operations.md#updates`.
- **Helm**: official upstream project charts and maintained `bjw-s/app-template` are
  allowed; unmaintained charts are not. `validate.sh` renders app-template CRs through
  the same pod-security gate. Pin app-version-sensitive chart images so
  Renovate tracks the app. See `docs/platform.md#helm`.
- **D4TA is one suite, one host** — `data.<SERVICES_DOMAIN>` carries the dashboard and
  modules. Don't reintroduce per-app hosts/deployment names. Chart `0.1.5+` owns
  proxy env/labels; FL0W and its browser are broad, the other modules are strict.
  The edge route comes from `EDGE_ROUTES.data`, so keep `d4ta.ingress.enabled`
  false; `d4ta.ingress.host` remains only for the suite's `PUBLIC_URL`. See
  `docs/apps.md#d4ta-multi-module-suite` and
  `docs/apps.md#d4ta-proxy-support`.
- **Edge routing** — one `EDGE_ROUTES` map in
  `targets/srv0/k3s-edge/values.yaml` is the only srv0 hostname inventory. It
  generates the `edge-tls` SANs, all `IngressRoute`s, and the `edge`-namespace
  ExternalName aliases, and is deployed as its own `srv0-edge` release. The
  Traefik HelmChart CR itself stays in `srv0-base`; the k3s Traefik addon is
  disabled. Traefik has one namespaced Role only: no ClusterRole and no
  base/apps Secret access. Routes are Traefik `IngressRoute`s; do not
  reintroduce Gateway/HTTPRoute or per-app route files. Private whole-app routes
  are websecure-only and must carry `private-access`. No per-app certs or
  wildcards. See `docs/public-edge.md`.
- **Traefik lifecycle** — the `traefik` chart is a pinned HelmChart CR in
  `srv0-base`, installed into `edge`; the repo keeps no CRD copy. The upstream
  chart's `crds/` installs them on first install, and
  `scripts/apply-traefik-crds.sh` re-renders the same pinned version and applies
  the CRDs server-side on upgrades. `scripts/k3s-server-config-common.yaml`
  disables the k3s addon. Do not re-enable it or add a Traefik ClusterRole.
- **PSA split** — `platform` and `apps-privileged` are the workload exception
  namespaces; `edge` is privileged because Traefik needs hostPorts, and
  `system-upgrade`/`kube-system` are system exceptions. `base` and `apps`
  enforce `baseline`. Put new hostNetwork/hostPath/hostPort/added-capability/
  `spc_t`/root workloads in the exception namespaces, never back into
  `base`/`apps`. Keep the stable `nfs-server.base.svc.cluster.local` alias for
  existing PVs when moving NFS.
- **App egress** — `apps` and `apps-privileged` allow DNS, public internet,
  same-namespace, apiserver and `base/ntfy`; do not restore broad `10.42/10.43`
  egress. Destination ingress policies
  are the app-to-app boundary. The proxy has a strict `:3128` allowlist and a
  broad `:3129` listener for arbitrary user-supplied content; add strict-app
  domains to `egress-proxy.yaml` instead of bypassing it. HostNetwork apps
  (currently Syncthing, for LAN local discovery — see `docs/security-review.md`
  AR-18), OpenCanary, and Linkwarden's monolith fallback stay direct.
- **Base egress** — `base` allows DNS, same-namespace, internet, apiserver, kubelet
  metrics, Alloy app metrics and the Jellyfin health probe; do not add base→LAN or
  general base→app egress.
- **Authelia access control is dual-source** — structural bypasses/catch-all stay in
  the charts; group/user rules live in `config/`. Don't add personal group names to
  the chart. See `docs/public-edge.md#authentication-and-access-control`.
- **Nextcloud OIDC** — `NEXTCLOUD_ADMIN_USER` must match an Authelia username; the
  chart enforces it. The `nextcloud-oidc-seed` hook pins `user_oidc`, seeds the
  provider, and syncs Authelia groups (`admins` → Nextcloud `admin`); don't configure
  the provider in the UI. See `docs/apps.md#nextcloud-oidc`.
- **Public-exposure MTU is static** — both ends pin 1280. srv0's traffic is
  double-encapsulated inside the GL.iNet's Mullvad WireGuard (interface MTU 1420),
  so the public-exposure outer must stay ≤1360. Don't raise it without re-measuring
  the Mullvad path. Keep VPN connection notifications. See `docs/tunnels.md`.

## Resource sizing

Every container picks a tier from `infra.resources` (shared by both charts through
the `k3s-common` library chart). Raw `memory:`/`cpu:` keys are rejected. The tier
table, derivation, deviations (`memLimit`, `cpu`, `custom`), and CPU-limit rules are
in `docs/platform.md#resource-sizing`.

Commands: `docs/operations.md#first-boot`, `docs/operations.md#deploy`, and
`docs/operations.md#scripts`. All docs: `docs/README.md`.
