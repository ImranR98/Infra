# AGENTS.md

Infra is the infrastructure-as-code repo for a multi-machine homelab. Everything a
target needs lives in `targets/<t>/`; shared logic sits in `scripts/`; secrets live in
the gitignored `config/`. There is no build step. `docs/` is the handbook; this file is
the rulebook.

Docs: start at `docs/README.md` (targets, paths, tunnels, docs map). Plain-English
walkthroughs live in `docs/deep-dives/` (public-exposure tunnel, remote-access VPN,
edge/auth, network policies/egress, storage/backups, deploy/config flow,
observability/alerting). Reference pages live in `docs/reference/`: `platform.md`
(K3s, storage, networking, hardware, resources), `operations.md` (deploy, updates,
backups, alerts, scripts), `apps.md` (app patterns and special cases), `security.md`
(accepted risks and reviewed controls). Do not re-open accepted risks without their
stated re-review trigger.

## Hard rules

- **Provision hosts only via the local Ansible role playbooks** — if
  `ansible-playbook` is missing, run `scripts/bootstrap-ansible.sh` once on the
  host first, then run `ansible/k3s-host.yml` on K3s hosts and
  `ansible/compose-host.yml` on Compose hosts after SSH'ing into the host; no
  raw installers or ad-hoc joins. The old `scripts/k3s-*.sh` / `prereqs.sh`
  bootstrap scripts were retired. See `docs/reference/platform.md#k3s-on-srv0`
  and `docs/decisions/0003-ansible-provisioning.md`.
- **Deploy srv0 from a clean local checkout with Helmfile** — use
  `scripts/deploy.sh diff|apply`; never rely on a remote Git source or an
  in-cluster Git poller. Existing K3s `HelmChart` CRs are health-gated by the
  deploy verification step. See `docs/decisions/0001-local-push-deployment.md`.
- **Get kubeconfig access through `scripts/kubeconfig-unlock.sh`** — the admin
  kubeconfig stays root-only (0600). Never restore group/world access or a permanent
  `KUBECONFIG`.
- **Leave `~/infra_state/` alone** — it holds `compose_live_state/` and
  `k3s_live_state/`.
- **Keep secrets out of git** — `config/`, `compose.private.yaml`, and
  `targets/*/compose/.env` are ignored. Optional backup config (`backup:`) lives
  in the same gitignored config file; the chart keeps the stack disabled until it
  is filled. See `docs/decisions/0002-gitignored-config.md` and
  `docs/deep-dives/deploy-and-config-flow.md#2-configuration-and-secrets-model`.
- **Don't read `config/` without explicit, section-scoped consent** — if a task
  can be done without reading anything under `config/`, do that instead of reading
  it. If reading a config file is unavoidable, structure the command to read only
  the relevant section (never a broad dump or whole-file read), present that exact
  command to the user, and only read the file after the user gives explicit consent
  for that section. Permission for one section is not permission for another: to
  read a different section, present the new command and get explicit consent again.
- **Never put secret values in HelmChart `valuesContent`** — HelmChart CRs are
  readable as ordinary resources. Create a Secret in the outer chart and use
  `valueFrom.secretKeyRef`; app-template `secrets` values are for non-sensitive
  chart data only.
- **New components need NetworkPolicies and `infra.resources` tiers** — raw
  `memory:`/`cpu:` keys are rejected by `validate.sh`. Native app workloads also keep
  the security baseline (no token automount unless the API is used,
  `allowPrivilegeEscalation: false`, drop `ALL`, `RuntimeDefault` seccomp); validation
  and Kyverno policies fail on regressions.
- **Policy as code** — Kyverno 1.20 CEL policies live in
  `targets/srv0/k3s-kyverno` and are tested with the same Kyverno CLI applied in
  validation/CI. Use `policies.kyverno.io/v1` `ValidatingPolicy` resources, not
  legacy `ClusterPolicy`. Pod Security Admission remains the namespace baseline.
- **Backups** — Velero + RustFS live in `targets/srv0/k3s-backup`. Every PVC
  must carry an explicit `auto-backup: "true"` or `"false"` decision (or
  `backup.infra/skip: "true"`); path-level `backup.infra/exclude` annotations are
  obsolete because Velero volume policies do not support them. RustFS data is
  local to srv0; off-machine replication is external to this repo. Velero
  volume schedules are declared in git; Compose state remains on the legacy
  D4TA State Backups path until a simpler replacement is added. See
  `docs/decisions/0004-velero-rustfs-backups.md`.
- **External watchdog** — vps0 runs Prometheus + blackbox-exporter +
  Alertmanager with config in `targets/vps0/compose/compose.yaml` and alerts to
  the external ntfy.sh fallback topic. Uptime Kuma was retired; do not add
  UI-managed monitor state.
- **Storage**: `nfs-apps` is the default RWX class, `local-apps` is the RWO local
  twin, and the static `hostpath` PV/PVCs pin the Main tree. Don't add other dynamic
  PVs or raw hostPath app data. Keep NFS exports narrow (LAN + pod CIDR; never `*`).
  `/exports/apps` uses `root_squash`; the only `no_root_squash` exceptions are the
  dedicated `nextcloud`, `meili`, `freshrss`, `remote-access`,
  `linkwarden-data`, and `open-webui-pipelines` exports for entrypoints that
  still run as root. Fixed-UID microVM data uses the five mapped
  `root_squash,anonuid/anongid` exports (`linkwarden-db`, `nextcloud-db`,
  `arrstack-media`, `immich-library`, `immich-media`). New `nfs-apps` PVs use
  `mountPermissions: "0777"`. Don't add another exception without review. See
  `docs/reference/platform.md#nfs-exports-and-ownership`.
- **Hardware**: use `infra.local/amd-igpu`, `infra.local/vaapi`, or
  `infra.local/conbee`; workloads are fixed to the current AMD/VAAPI/ConBee board.
  No generic Intel/dGPU resources. Home Assistant uses the `platform` `ha-dbus-proxy`
  DaemonSet (only `org.bluez`); don't mount the host `/run/dbus/system_bus_socket`
  in HA. See `docs/reference/platform.md#hardware`.
- **Renovate**: app repos extend `renovate-preset.json`; non-major app PRs auto-merge
  after `test`, majors wait on the Dependency Dashboard. Infra PRs are never
  auto-merged. Never hand-pin an app digest. See `docs/reference/operations.md#updates`.
- **Helm**: official upstream project charts and maintained `bjw-s/app-template` are
  allowed; unmaintained charts are not. `validate.sh` renders app-template CRs through
  the policy gate, validates values schemas, and runs Helm unit tests and Kyverno CLI.
  Pin app-version-sensitive chart images so Renovate tracks the app. New
  CRD-bearing infrastructure charts are installed as direct Helmfile releases with
  `targets/srv0/k3s-*/Chart.yaml` lock files; Pin tool versions in `versions.env`.
  See `docs/reference/platform.md#helm` and `docs/decisions/0001-local-push-deployment.md`.
- **Routing and storage decisions are settled** — Traefik IngressRoutes and
  in-cluster NFS are intentional (`docs/decisions/0006-traefik-and-nfs.md`).
  Don't migrate to Gateway API or replace NFS without meeting the stated
  re-review triggers.
- **D4TA is one suite, one host** — `data.<SERVICES_DOMAIN>` carries the dashboard and
  modules. Don't reintroduce per-app hosts/deployment names. Chart `0.1.5+` owns
  proxy env/labels; FL0W and its browser are broad, the other modules are strict.
  The edge route comes from `EDGE_ROUTES.data`; keep `d4ta.ingress.enabled` false and
  `d4ta.ingress.host` only for `PUBLIC_URL`. See `docs/reference/apps.md#d4ta-multi-module-suite`.
- **Edge routing** — one `EDGE_ROUTES` map in
  `targets/srv0/k3s-edge/values.yaml` is the only srv0 hostname inventory. It
  generates `edge-tls` SANs, all `IngressRoute`s, and the `edge` ExternalName aliases,
  and is deployed as its own `srv0-edge` release. The Traefik HelmChart CR stays in
  `srv0-base`; the k3s Traefik addon is disabled. Traefik has one namespaced Role
  only: no ClusterRole and no base/apps Secret access. Do not reintroduce
  Gateway/HTTPRoute or per-app route files. Private whole-app routes are
  websecure-only and must carry `private-access`. No per-app certs or wildcards. See
  `docs/reference/security.md` and `docs/reference/platform.md#edge-and-routing`.
- **Traefik lifecycle** — the `traefik` chart is a pinned HelmChart CR in
  `srv0-base`, installed into `edge`; the repo keeps no CRD copy. The upstream
  chart's `crds/` installs them on first install, and
  `scripts/apply-traefik-crds.sh` re-renders the pinned version and applies CRDs
  server-side on upgrades. Do not re-enable the addon or add a Traefik ClusterRole.
- **PSA split** — `platform`, `apps-privileged` and `backup` (Velero
  node-agent hostPath) are the workload exception namespaces; `edge` is
  privileged because Traefik needs hostPorts, and
  `system-upgrade`/`kube-system` are system exceptions. `base`, `apps` and
  `kyverno` enforce `baseline`. Put new
  hostNetwork/hostPath/hostPort/added-capability/`spc_t`/root workloads in the
  exception namespaces, never back into `base`/`apps`. Keep the stable
  `nfs-server.base.svc.cluster.local` alias for existing PVs when moving NFS.
- **App egress** — `apps` and `apps-privileged` allow DNS, public internet,
  same-namespace, apiserver and `base/ntfy`; do not restore broad `10.42/10.43`
  egress. Destination ingress policies are the app-to-app boundary. The proxy has a
  strict `:3128` allowlist and a broad `:3129` listener; add strict-app domains to
  `egress-proxy.yaml` instead of bypassing it. HostNetwork apps (currently Syncthing
  for LAN local discovery — see `docs/reference/security.md#accepted-risks` AR-18),
  OpenCanary, and Linkwarden's monolith fallback stay direct.
- **Base egress** — `base` allows DNS, same-namespace, internet, and apiserver only;
  do not add base→LAN or general base→app egress. Kubelet metrics/Alloy app scrapes
  and health probes belong to the `platform` egress policy.
- **Authelia access control is dual-source** — structural bypasses/catch-all stay in
  the charts; group/user rules live in `config/`. Don't add personal group names to
  the chart. See `docs/reference/security.md#authentication-and-access-control`.
- **Nextcloud OIDC** — `NEXTCLOUD_ADMIN_USER` must match an Authelia username; the
  chart enforces it. The `nextcloud-oidc-seed` hook pins `user_oidc`, seeds the
  provider, and syncs Authelia groups (`admins` → Nextcloud `admin`); don't configure
  the provider in the UI. See `docs/reference/apps.md#nextcloud-oidc`.
- **Public-exposure MTU is static** — both ends pin 1280. srv0's upstream path
  may add its own encapsulation overhead, and the public-exposure outer header
  adds roughly 60 bytes, so the inner MTU must stay well below the path MTU.
  Don't raise it without re-measuring. Keep VPN connection notifications. See
  `docs/README.md#tunnels-and-remote-access` and
  `docs/deep-dives/public-exposure-tunnel.md`.

## Resource sizing

Every container picks a tier from `infra.resources` (shared by both charts through
the `k3s-common` library chart). Raw `memory:`/`cpu:` keys are rejected. The tier
table, derivation, deviations (`memLimit`, `cpu`, `custom`), and CPU-limit rules are
in `docs/reference/platform.md#resource-sizing`.

Commands: `docs/reference/operations.md#first-boot`, `docs/reference/operations.md#deploy`, and
`docs/reference/operations.md#scripts`.
