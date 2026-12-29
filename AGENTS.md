# AGENTS.md

Infra is the infrastructure-as-code repo for a multi-machine homelab. Everything a
target needs lives in `targets/<TARGET>/`; shared logic sits in `scripts/`; secrets live in
the gitignored `config/`. There is no build step. `docs/` is the handbook; this file is
the rulebook.

Docs: start at `docs/README.md` (guided tour, how-tos, reference, decisions). Read the
[guided tour](docs/guide/00-start-here.md) for the system model and the
[decision index](docs/decisions/README.md) for why choices exist and what was learned.
Do not re-open accepted risks in [Security](docs/reference/security.md#accepted-risks)
without their stated re-review trigger.

## Hard rules

- **Provision nodes only via `scripts/k3s-server.sh`/`k3s-join.sh`** — no raw
  installers or ad-hoc joins. See `docs/reference/platform.md#k3s-on-srv0`.
- **Get kubeconfig access through `scripts/kubeconfig-unlock.sh`** — the admin
  kubeconfig stays root-only (0600). Never restore group/world access or a permanent
  `KUBECONFIG`. The script replaces `~/.kube/config` with a symlink while active; run
  it only on the target host and on a session without an important personal kubeconfig.
- **Leave `~/infra_state/` alone** — it holds `compose_live_state/` and
  `k3s_live_state/`.
- **Keep secrets out of git** — `config/`, `compose.private.yaml`, and
  `targets/*/compose/.env` are ignored. See
  `docs/decisions/0003-gitignored-config-and-secrets.md`.
- **Don't read `config/` without explicit, section-scoped consent** — if a task
  can be done without reading anything under `config/`, do that instead of reading
  it. If reading a config file is unavoidable, structure the command to read only
  the relevant section (never a broad dump or whole-file read), present that exact
  command to the user, and only read the file after the user gives explicit consent
  for that section. Permission for one section is not permission for another: to
  read a different section, present the new command and get explicit consent again.
- **Never put secret values in HelmChart `valuesContent`** — HelmChart CRs are
  readable as ordinary resources. Create a Secret in the outer chart and use
  `valueFrom.secretKeyRef` or a Secret volume. The one known exception is Authelia's
  `jwksKey` (its chart has no external-secret path); do not copy that pattern.
- **New components need NetworkPolicies and `infra.resources` tiers** — raw
  `memory:`/`cpu:` keys are rejected by `validate.sh`. Native app workloads also keep
  the security baseline (no token automount unless the API is used,
  `allowPrivilegeEscalation: false`, drop `ALL`, `RuntimeDefault` seccomp); validation
  fails on regressions.
- **Storage**: `nfs-apps` is the default RWX class, `local-apps` is the RWO local
  twin, and static `hostpath`/`nfs` PV/PVCs pin the Main tree and media. Don't add
  other dynamic PVs or raw hostPath app data. Keep NFS exports narrow (LAN + pod CIDR;
  never `*`). `/exports/apps` uses `root_squash`; the only `no_root_squash` exceptions
  are the dedicated `nextcloud`, `meili`, `freshrss`, `remote-access`,
  and `linkwarden-data` exports for entrypoints that still run as root.
  Fixed-UID microVM data uses the seven mapped
  `root_squash,anonuid/anongid` exports (`linkwarden-db`, `nextcloud-db`,
  `arrstack-media`, `immich-library`, `immich-media`, `tvtrack-data`,
  `filebrowser-main`). New dynamic
  `nfs-apps` claims get `mountPermissions: "0777"` from the StorageClass; static
  PVs do not. Don't add another exception without review. See
  `docs/reference/storage.md#nfs-exports-and-ownership` and
  `docs/decisions/0011-storage-ownership-and-nfs-exceptions.md`.
- **Hardware**: use `infra.local/amd-igpu`, `infra.local/vaapi`,
  `infra.local/conbee`, or `infra.local/kvm` (single-instance on-demand emulator
  only, decision 0021); workloads are fixed to the current AMD/VAAPI/ConBee
  board. No generic Intel/dGPU resources. Home Assistant uses the `platform` `ha-dbus-proxy`
  DaemonSet (only `org.bluez`); don't mount the host `/run/dbus/system_bus_socket`
  in HA. See `docs/reference/platform.md#hardware`.
- **Renovate**: app repos extend `renovate-preset.json`; non-major app PRs auto-merge
  after `test`, majors wait on the Dependency Dashboard. Infra PRs are never
  auto-merged. Never hand-pin an app digest. See
  `docs/decisions/0016-renovate-and-image-policy.md`.
- **Helm**: official upstream project charts are allowed; unmaintained charts are
  not, and the removed `app-template` pattern is not reintroduced. Pin
  app-version-sensitive chart images so Renovate tracks the app. See
  `docs/decisions/0004-upstream-charts-first.md`.
- **D4TA is one suite, one host** — `data.<SERVICES_DOMAIN>` carries the dashboard and
  modules. Don't reintroduce per-app hosts/deployment names. Proxy modes: FL0W is
  broad, `home`/`dscpln`/`watxt` strict, and TAG5 direct (its web-push client ignores
  `NODE_USE_ENV_PROXY`). The D4TA chart owns proxy env wiring; the srv0 chart creates
  the env ConfigMaps. The edge route comes from `edge.routes.data`; keep
  `d4ta.ingress.enabled` false and `d4ta.ingress.host` only for `PUBLIC_URL`. See
  `docs/reference/apps.md#d4ta-multi-module-suite` and
  `docs/decisions/0010-d4ta-single-suite-and-proxy-modes.md`.
- **Edge routing** — one `edge.routes` map in
  `targets/srv0/chart/values.yaml` is the only srv0 hostname inventory. It
  generates `edge-tls` SANs, all `IngressRoute`s, and the `edge` ExternalName aliases
  in the single `srv0` release (chart templates under `chart/templates/edge/`).
  The Traefik HelmChart CR lives in the same chart
  (`chart/templates/base/network/traefik.yaml`); the k3s Traefik addon is disabled.
  Traefik has one namespaced Role in `edge` only: no ClusterRole and no base/apps
  Secret access. Do not reintroduce Gateway/HTTPRoute or per-app route files. Private
  whole-app routes are websecure-only and must carry `private-access`. No per-app
  certs or wildcards. See `docs/reference/edge.md` and
  `docs/decisions/0006-edge-namespace-and-namespaced-traefik.md`.
- **Traefik lifecycle** — the `traefik` chart is a pinned HelmChart CR in the
  `srv0` chart, installed into `edge`; the repo keeps no CRD copy. The upstream
  chart's `crds/` installs them on first install, and
  `scripts/apply-traefik-crds.sh` re-renders the pinned version and applies CRDs
  server-side on upgrades. Do not re-enable the addon or add a Traefik ClusterRole.
- **PSA split** — `platform` and `apps-privileged` are the workload exception
  namespaces; `edge` is privileged because Traefik needs hostPorts, and
  `system-upgrade`/`kube-system` are system exceptions. `base` and `apps` enforce
  `baseline`. Put new hostNetwork/hostPath/hostPort/added-capability/`spc_t`/root
  workloads in the exception namespaces, never back into `base`/`apps`. Keep the
  stable `nfs-server.base.svc.cluster.local` alias for existing PVs when moving NFS.
- **App egress** — `apps` and `apps-privileged` allow DNS, public internet,
  same-namespace, apiserver and `base/ntfy`; do not restore broad `10.42/10.43`
  egress. Destination ingress policies are the app-to-app boundary. The proxy has a
  strict `:3128` allowlist and a broad `:3129` listener; add strict-app domains to
  `network/egress-proxy.yaml` instead of bypassing it. HostNetwork apps (currently
  Syncthing for LAN local discovery — see AR-18), OpenCanary, and Linkwarden's
  monolith fallback stay direct. See
  `docs/decisions/0008-default-deny-egress-and-opt-in-proxy.md`.
- **Base egress** — `base` allows DNS, same-namespace, internet, and apiserver only;
  do not add base→LAN or general base→app egress. Metrics scraping belongs to
  Alloy in `platform` (see `egress-platform.yaml`); health probes belong to the
  `platform` egress policy.
- **Authelia access control is dual-source** — structural bypasses/catch-all stay in
  the charts; group/user rules live in `config/`. Don't add personal group names to
  the chart. See `docs/decisions/0009-authelia-dual-source.md`.
- **Nextcloud OIDC** — `nextcloud.adminUser` must match an Authelia username; the
  chart enforces it. The `nextcloud-oidc-seed` hook installs/updates `user_oidc`
  from the Nextcloud app store, seeds the provider, and syncs Authelia groups
  (`admins` → Nextcloud `admin`); don't configure the provider in the UI. See
  `docs/reference/apps.md#nextcloud-oidc`.
- **Public-exposure MTU and notifications are static/deliberate** — the hub and
  srv0 client configs pin MTU 1280; the inner VPN uses 1120 (1280 minus 160
  bytes of AWG overhead). Outer encapsulation adds overhead, so do not raise
  MTU without re-measuring. The preboot peer config has no
  explicit MTU line; review it separately if MTU assumptions change. Keep VPN/tunnel
  notifications and the public `ntfy.sh` preboot fallback. See
  `docs/guide/05-tunnels-and-remote-access.md` and
  `docs/decisions/0017-public-exposure-mtu-and-notifications.md`.
- **Targets** — don't SSH into external servers without the user's explicit consent.
  When consent is given, prefer LAN routes over internet routes. Look up targets in
  `~/.ssh/config` when the user doesn't provide connection details.
- **Other repos** — if the user mentions another repo without a path, look under
  `~/Main/Code` first.
- **Documentation** — behavior changes update the canonical guide/reference/how-to
  page and, if the choice or lesson is durable, a decision record. Do not copy
  volatile inventories (versions, alert tables, route/middleware order, export
  lists) into prose; link to source or the single reference table. Run
  `bash scripts/validate.sh <target>` (or the docs check) before committing docs.

## Layout conventions

- **Values ownership**: `targets/srv0/config_template/values.yaml` (copied to
  `config/srv0/values.yaml`) owns every deployment-configurable key for the single
  `srv0` release. `targets/srv0/chart/values.yaml` owns only committed chart
  structure: `edge.routes`, D4TA image/resource/proxy defaults, and
  `frigate.model.*`. Never duplicate a leaf key
  between the config template and chart values (`validate.sh` checks this); keep
  `d4ta.namespace` in sync with `platform.network.namespaces.appsPrivileged`.
  Config keys are nested lowerCamelCase sections by owner (`platform`, `edge`,
  `authelia`, per-app maps); flat UPPER_SNAKE keys are rejected by `validate.sh`.
  Helm dependency schema keys (`d4ta`) stay top-level in chart values.
- **K3s templates**: the single chart lives in `targets/srv0/chart/`.
  `chart/templates/base/` is grouped into `cluster/`, `network/`, `storage/`,
  `security/`, `services/`, `observability/`; `chart/templates/apps/` holds one
  app per file (or a folder when multi-component, e.g. `immich/`) plus
  `d4ta/`; `chart/templates/edge/` holds certs, routes, middlewares and rate
  limits. Shared Helm helpers live in `chart/templates/_*.tpl`. Chart files
  (scripts, alerting/Falco configs) live in `chart/files/`.
- **Template order**: inside an app template keep docs ordered ConfigMap/Secret →
  PV/PVC → workload/HelmChart → Service/EndpointSlice → NetworkPolicy → hook Job.
  Keep app hook scripts under `files/` (e.g. `files/immich-seed.sh`), passing
  deployment values via env instead of Helm templating when practical.
- **Network policies**: all namespace baseline ingress/egress policies live in
  `chart/templates/base/network/` (one file per namespace/concern); app-specific
  destination ingress policies stay with the app template.
- **Target-local files**: K3s host config lives in `targets/srv0/k3s/`, image
  build sources in `targets/srv0/nfs-server/`, and target-local scripts under
  `targets/<TARGET>/<COMPONENT>/` (e.g. `targets/vps0/authelia/render.sh`).
- **Compose**: use 2-space YAML indent and kebab-case service/container/volume
  names. vps0 splits concerns into `compose.yaml` (`include:` list + networks/
  volumes), `compose.configs.yaml` (interpolated `configs: content:` blocks),
  and `compose.{edge,apps}.yaml`; verbatim bind mounts stay under
  `compose/files/`.

## Resource sizing

Every container picks a tier from `infra.resources` (shared helpers in
`chart/templates/_resources.tpl`). Raw `memory:`/`cpu:` keys are rejected; there
are no static exceptions in `chart/values.yaml`. The tier
table, derivation, deviations (`memLimit`, `cpu`, `custom`), and CPU-limit rules are
in `docs/reference/platform.md#resource-sizing`.

Commands: `docs/how-to/first-boot.md`, `docs/how-to/deploy.md`, and
`docs/reference/scripts.md`.
