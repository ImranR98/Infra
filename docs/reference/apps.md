# Apps reference

App patterns and special platform contracts. The chart and Compose files are
authoritative for the current app set. For adding a workload, use [Add an
app](../how-to/add-an-app.md); for the walkthrough, read [Platform, workloads,
and apps](../guide/02-platform-workloads-and-apps.md).

## Where apps run

- **`srv0` (K3s):** most long-lived apps — media, photos, files, home
  automation, dashboards, observability, and infrastructure.
- **`vps0` (Compose):** public edge and apps that terminate there (Plausible,
  Send, Shlink, Uptime Kuma, Dozzle, Vector, public-exposure hub, etc.).
- **`bigpc` (Compose):** local llama.cpp (ROCm), Open WebUI + Pipelines + Redis, and the D4TA archive agent.
- **`pc` (Compose):** local llama.cpp (Intel SYCL).
- **`rpi` (Compose):** go2rtc camera stream feeding the NVR.

Apps change; do not encode the current app inventory into platform rules unless
the app has a special contract.

## Adding an app

See [Add an app](../how-to/add-an-app.md). Summary: prefer an upstream chart or
native manifest, keep secrets in outer-chart Secrets, split config-template
keys from committed chart values, use `infra.resources` tiers, preserve the pod
security baseline, choose an egress mode, add NetworkPolicies, label app state
for backups, add an `edge.routes` entry, pin images, validate, deploy, verify.

## Special contracts

### Arr stack

Radarr, Sonarr, Prowlarr, Seerr, and FlareSolverr share the `arr-stack`
Deployment in `apps`; qBittorrent runs in `apps-privileged`, and the arr apps'
download client must point at
`qbittorrent.apps-privileged.svc.cluster.local:8080`.

`targets/srv0/chart/files/arr-config-sync.sh` is the source of truth for arr
stack tuning. The chart runs it only through the deploy-time
`arr-config-sync-apply` hook Job on install/upgrade, with a temporary
`pods/exec` Role in `apps` only; the hook Job, ConfigMap, ServiceAccount and
RBAC are removed after success so nothing runs or holds exec access between
deploys. It reconciles:

- Prowlarr sync profile minimum seeders and equal indexer priorities, removes
  indexers that cannot pass Cloudflare with FlareSolverr, and keeps
  TorrentDownload off FlareSolverr.
- Radarr/Sonarr quality profile `6`: a preferred merged WEB 720p/1080p tier
  (so seeders and size decide within it), ordered Bluray/HDTV and SD/DVD
  fallbacks, upgrades cut off at the preferred tier, and full exclusion of
  CAM-like, 2160p, and Remux releases (including a negative `CAM-like reject`
  custom format).
- Quality Definition per-minute size caps.

UI changes to these settings are overwritten by the next deploy's sync; update
the script and deploy instead. qBittorrent's `max_ratio_act: 0` (`Pause them`)
setting is a one-time manual configuration in its own UI (already applied),
not part of this sync; do not put qBittorrent credentials in the script.

### Nextcloud OIDC

Nextcloud uses Authelia as its OIDC provider through `user_oidc`; it is **not**
a forward-auth route. The chart's `nextcloud-oidc-seed` hook installs/updates
the app from the Nextcloud app store, sets PHP proxy settings, upserts the
provider, defaults the login page to Authelia, and syncs users/groups.
`nextcloud.adminUser` must match an Authelia username (the provider maps
`preferred_username` to the Nextcloud UID). The hook maps Authelia `admins` to
the Nextcloud `admin` group, adds other groups by name, and resets the local
admin password to `nextcloud.adminPassword` if it drifts, so `/login?direct=1`
remains a break-glass path. Do not configure the provider in the UI.

### D4TA (multi-module suite)

D4TA is one suite with one chart, one hostname (`data.<SERVICES_DOMAIN>`), and
one private config checkout. Modules talk over Services; do not split into
per-module hosts or deployment names. Module notifications go through the
D4TA home relay to the shared `srv0_services_notifications` ntfy topic. The
route is `edge.routes.data`; keep
`d4ta.ingress.enabled: false` (`d4ta.ingress.host` is still used for
`PUBLIC_URL`, and validation checks it matches `data.<SERVICES_DOMAIN>`).
D4TA runs in `apps-privileged`; keep `d4ta.namespace` in sync with
`platform.network.namespaces.appsPrivileged`.

Proxy modes: `home`, `dscpln`, and `watxt` are **strict** (`:3128`); `flow` is
**broad** (`:3129`, arbitrary user URLs); `tags` is **direct** because TAG5's
web-push client uses `https.request` and ignores `NODE_USE_ENV_PROXY`. The srv0
chart creates `egress-proxy-env` and `egress-proxy-broad-env`; module choices
live in `targets/srv0/chart/values.yaml` under `d4ta.proxy.modules`, and Squid
ACLs live in `templates/base/network/egress-proxy.yaml`.

### Immich contract

Immich's pods are partly HelmChart inline values: the API `immich-server` runs
as a Kata microVM, while GPU `immich-worker` and `immich-machine-learning` stay
on runc. OAuth, ffmpeg, password-login, and library settings are declared in
the outer-chart `immich-config` Secret and mounted read-only in both server and
worker (`IMMICH_CONFIG_FILE`); the `immich-seed` hook only creates the initial
admin through the scoped `helm-hooks` ServiceAccount. Do not expect the generic
rendered-manifest microVM security check to inspect the HelmChart pod values.
It uses strict proxy mode. Storage: `immich-library-nfs` and read-only
`immich-external-media` dedicated exports (UID 1000), DB on
`nfs-apps`/`local-apps` as chart defines. External library scan runs every 10
minutes with inotify watching disabled (NFS).

### Authelia

Authelia runs as a native single-replica Deployment in `base`
(`chart/templates/base/security/authelia/deployment.yaml`) with its PostgreSQL
and Redis sidecars in the same Kata microVM; cert-manager is also a microVM.
The final Authelia configuration is rendered from
`chart/files/authelia/configuration.yaml.tpl` into ConfigMap `authelia`;
deployment-specific access rules still come from
`authelia.accessControlRules`. The chart-generated `authelia` session/reset
Secrets are replaced by outer-chart Secret `authelia-internal`, which reuses
existing values through Helm lookup. PostgreSQL and Redis data use
`local-apps` RWO PVCs (`authelia-db-local-pvc`, `authelia-session-local-pvc`)
to avoid virtiofsd/NFS root-squash changes. Remove the old upstream Authelia
HelmChart before creating the native resources; its ConfigMap/Deployment/Service
names conflict until uninstalled.

### FileBrowser

FileBrowser runs as a Kata microVM in `apps-privileged`. Its SQLite/cache state
remains on the `local-apps` `filebrowser-pvc`; the Main tree is mounted at
`/main` from the dedicated `filebrowser-main-pvc` NFS claim backed by the
mapped UID-1000 `filebrowser-main` export. It no longer uses `spc_t` or the
host local-Main PV; do not re-add them. OIDC remains its only login method and
the source rules keep `Infra/state_backups` and `Infra/config` out of the UI.

### Open WebUI contract

Open WebUI, Pipelines, and Redis run in Compose on bigpc beside llama.cpp
(decision 0019). State lives under `${COMPOSE_STATE_DIR}/open-webui/`; the
service publishes port 8081 and srv0 Traefik reaches it through a selectorless
`open-webui` Service + EndpointSlice in `apps` while keeping the
`gpt.<SERVICES_DOMAIN>` route and OIDC redirect URLs unchanged. Authelia OIDC
stays configured on srv0 (`authelia.oidcClients.openWebUi`); the client secret
must also be supplied to bigpc's gitignored `config/bigpc/compose.env` as
`OPEN_WEBUI_OIDC_CLIENT_SECRET`. Authelia groups map into app roles via
`OPEN_WEBUI_ALLOWED_ROLES`/`OPEN_WEBUI_ADMIN_ROLES` (default `admins`). Do not
configure users/roles manually in the UI if they should be reproducible from
config. There is no srv0 NFS export for Pipelines anymore.

### OpenCode sandbox

`opencode` is a single-replica Kata microVM in `apps-privileged` for a
persistent OpenCode coding sandbox. The full pinned Ubuntu devcontainer image
has an ephemeral rootfs; the startup script installs/updates OpenCode from the
official installer and bootstraps Homebrew into persistent PVCs. UID 1000 has
passwordless sudo inside the guest for transient apt installs; this is the
deliberate AR-23 exception and still forbids host integration. `$HOME`
(`/home/codespace/persist`) and `/home/linuxbrew/.linuxbrew` are persistent
`local-apps` PVCs; its config and provider credentials live container-local
under `~/.config/opencode` and `~/.local/share/opencode` and are configured
separately from the host (nothing is shared). The container working directory
and OpenCode default workspace are `$HOME/workspace` (created at startup).
`HOME` remains the persistent root for config/data; the managed service's
default location is pointed at the workspace via `OPENCODE_TEST_HOME`.
Container-only guidance lives in the system config at `/etc/opencode`.

Cluster access is read-only via the `opencode-reader` ServiceAccount,
projected short-lived token, and a ConfigMap kubeconfig (`tokenFile`); the
explicit ClusterRole grants no Secrets/exec/write access. Narrow NetworkPolicies
allow Prometheus/Loki and a Grafana Viewer token
(`scripts/opencode-grafana-token.sh` creates `opencode-grafana-token`) for
observability. Helm release history remains unavailable because Helm stores
releases in Secrets.

An init container preinstalls persistent tools: Homebrew `kubectl`/`helm`,
official Temurin JDK 21, and official Android command-line tools/platform-tools
plus current platform/build-tools under `$HOME/android-sdk`; Flutter is not
globally installed. The headless emulator is `deployment/android-emulator`
(default replicas 0, using `infra.local/kvm`, pinned `budtmo/docker-android`,
`EMULATOR_HEADLESS=true`, `EMULATOR_GPU=off`); only the opencode pod can reach
its ADB port 5555, and OpenCode may only scale that Deployment up/down. The
`android-emulator-script` ConfigMap ships an `android-emulator` helper on the
sandbox `PATH` (`up`/`down`/`status`) without running tests itself. The
opencode container uses a custom 16Gi memory limit so Flutter/Gradle/Kotlin
builds fit alongside OpenCode without reducing the project's checked-in Gradle
heap. See
[decision 0021](../decisions/0021-opencode-cluster-access-and-emulator.md).

The init container also configures git's HTTPS credential helper from `gh`.
`gh` is authenticated via `GH_TOKEN` rendered from the gitignored
`opencode.githubToken`; use a dedicated scoped token and keep it out of git.
The `cluster-security-review` skill lives in the repo at
`.agents/skills/cluster-security-review/SKILL.md` (like the other repo skills),
so it is available in sandbox sessions opened in an Infra checkout. It defaults
to reviewing since its last-completed marker
(`~/.local/state/opencode/cluster-review/last-reviewed`, 24h fallback) and
correlates Kubernetes events/workloads, pod logs, Loki/Falco, Prometheus, and
Grafana alerts read-only.

Expose it at `oc.<platform.domain>`. Authelia forward-auth protects the web UI,
while `/api`, `/auth`, and `/openapi.json` bypass it for CLI/mobile pairing;
OpenCode's own password/session auth protects those paths. Pair with
`opencode pair --url https://oc.<platform.domain>`; links are single-use/5
minutes and paired sessions persist across restarts while the Secret password
stays stable. No OpenTunnel relay, DNS-01 certificate, or Cloudflare token is
used. See [decision 0020](../decisions/0020-opencode-sandbox.md).

### Frigate model and devices

`yolov9-t-320.onnx` is the YOLOv9-t model exported at 320×320 for the Frigate
ROCm/ONNX detector. Source weights:
<https://github.com/WongKinYiu/yolov9/releases/download/v0.1/yolov9-t-converted.pt>.
Build with the Frigate object-detector Dockerfile using `MODEL_SIZE=t` and
`IMG_SIZE=320`; expected graph: input `float32` NCHW `[1, 3, 320, 320]`
(`images`), output `float32` `[1, 84, 2100]` (`output0`), IR 10 / opset 18.
SHA-256:
`1faaa8baafd9b9075f700e589701ca004f2d9fb98b2138fb2d778607a7783fbb`.

The file is not committed. It is published as the `frigate-model-v1` GitHub
Release asset and fetched into the config PVC by the `ensure-model`
initContainer in `targets/srv0/chart/templates/apps/frigate.yaml`, which
verifies the SHA-256 before Frigate starts. A local copy under
`targets/srv0/assets/*.onnx` is gitignored.

Frigate requests `infra.local/amd-igpu`; the generic device plugin grants the
AMD GPU nodes `/dev/kfd`, `/dev/dri/card1` mapped to `card0`, and
`/dev/dri/renderD128` (VAAPI uses the render node). Frigate is unprivileged and
does not receive arbitrary host devices; for a USB camera add `/dev/video*` to
the plugin config and request it as a resource first.

### Frigate cameras

`frigate.additionalConfig` in `targets/srv0/config_template/values.yaml` holds
machine-specific go2rtc streams and camera definitions. Examples:

- **LAN IP camera over RTSP:** add `inputs` entries like
  `rtsp://user:password@<LAN_IP>:554/stream1` with `detect` and `record` roles,
  then set `detect` width/height/fps and optional per-camera record retention.
- **USB camera on the Frigate node:** Frigate is unprivileged and only receives
  plugin-granted devices; add `/dev/video*` to the plugin config and request it
  as a resource first, then use `/dev/video0` with the `detect` role.
- **HTTP/MJPEG source:** `http://<LAN_IP>/cgi-bin/video.cgi?type=mjpeg` with the
  `detect` role.
- **go2rtc restream:** add the source under `go2rtc.streams` (e.g.
  `backyard: rtsp://...`) and consume `rtsp://127.0.0.1:8554/backyard` with
  `detect` and `record` roles.

Use `{FRIGATE_*}` tokens in this config; Frigate substitutes them at runtime.
GUI config-editor changes do not survive restarts — copy them back into
`config/srv0/values.yaml`.
