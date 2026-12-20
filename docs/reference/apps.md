# Apps

Back to [docs index](../README.md).

Apps are the changing layer above the infrastructure. This page covers
deployment patterns and special platform contracts; the charts and Compose files
in `targets/` are authoritative for the current set. For background, see the
deep dives on [edge/auth](../deep-dives/edge-and-auth.md),
[network policies and egress](../deep-dives/network-policies-and-egress.md),
[storage and backups](../deep-dives/storage-and-backups.md), and
[deploy/config flow](../deep-dives/deploy-and-config-flow.md).

## Where apps run

- **`srv0` (K3s)** — most long-lived apps: media, photos, files, home automation,
  and other services. Examples include Immich, Jellyfin, Frigate, Home Assistant
  and Nextcloud; the chart values are the real list.
- **`vps0` (Compose)** — the public edge and apps that terminate there. Examples
  include Plausible, Uptime Kuma and the public-exposure hub.
- **`bigpc` (Compose)** — local model inference via llama.cpp (ROCm) and the
  D4TA archive agent.
- **`pc` (Compose)** — local llama.cpp (Intel SYCL).
- **`rpi` (Compose)** — a camera stream feeding the NVR.

Apps change. Do not use this page as the inventory, and do not encode the current
set into infrastructure decisions unless the app has a special platform contract.

## Adding an app

1. Prefer an official upstream chart; use a native Deployment/StatefulSet when
   the chart cannot express the workload. Keep
   credentials in a Secret in the outer chart and reference them with
   `valueFrom.secretKeyRef`; never put secret values in HelmChart `valuesContent`.
   Add the app under `targets/srv0/chart/templates/apps/<app>.yaml` (or an
   `<app>/` folder for a multi-component app) in the standard resource order:
   ConfigMap/Secret → PV/PVC → workload/HelmChart → Service/EndpointSlice →
   NetworkPolicy → hook Job. Put deployment keys only in
   `targets/srv0/config_template/values.yaml`; chart-owned defaults stay in
   `targets/srv0/chart/values.yaml`. Or add a Compose service in the target's
   `compose.yaml` (vps0: the relevant `compose.<domain>.yaml` include; add new
   interpolated config to `compose.configs.yaml`).
2. Pick resources from the `infra.resources` tiers and request a device through
   `infra.local/*` if the workload needs one.
3. Add ingress and edge exposure per
   [Platform: adding a public route](platform.md#adding-a-public-route) and
   [Edge routing and authentication](../deep-dives/edge-and-auth.md).
4. Add NetworkPolicies for pod-to-pod access (see
   [Network policies and egress](../deep-dives/network-policies-and-egress.md)).
5. Keep the pod security baseline: no service-account token unless the app calls
   the API, `allowPrivilegeEscalation: false`, drop `ALL` capabilities with
   explicit adds, and `RuntimeDefault` seccomp. `validate.sh` checks native
   workloads.
6. Decide egress: direct internet, strict proxy, or broad proxy (see
   [Network policies and egress](../deep-dives/network-policies-and-egress.md)). Label the pod
   `egress-proxy: "true"` only when it is ready to lose direct egress.
   `bash scripts/egress-report.sh 24h` shows what it uses.
7. Label persistent app state `auto-backup: "true"` and exclude rebuildable
   caches (see [Storage and backups](../deep-dives/storage-and-backups.md)).
8. Pin images by immutable tag/digest; let Renovate manage upgrades (see
   [Deploy and config flow](../deep-dives/deploy-and-config-flow.md)).
9. Deploy through [Operations: deploy](operations.md#deploy).

## Backup labels

The label/exclusion mechanics live in
[Storage and backups](../deep-dives/storage-and-backups.md). Labelled PVCs are copied by the
backup task; rebuildable caches and replaceable bulk data stay out.

## Special cases

These are the app-level contracts that reach into the platform.

### Nextcloud OIDC

Nextcloud uses Authelia as its OIDC provider through `user_oidc`; it is not a
forward-auth route. The chart's seed hook installs or updates `user_oidc` from
the Nextcloud app store, sets Nextcloud's PHP proxy settings, upserts the
provider, defaults the login page to Authelia, and syncs users/groups.
`nextcloud.adminUser` must match an Authelia username because the provider maps
`preferred_username` to the Nextcloud UID. The hook maps Authelia
`admins` to the Nextcloud `admin` group and other groups by name (additive), and
resets the local admin password to `nextcloud.adminPassword` if it has drifted, so
`/login?direct=1` remains a valid break-glass path.

### Yamtrack OIDC and Jellyfin webhook

Yamtrack runs with PostgreSQL and Redis in one Kata microVM in `apps`. Its
upstream entrypoint needs root inside the guest; the pod stays on the normal
microVM security rules and has no host integration. PostgreSQL is the only
durable store (`yamtrack-db-pvc` on `local-apps`); Redis is scratch state.

The `tvtrack` edge route (`tvtrack.<SERVICES_DOMAIN>`) is native Authelia OIDC,
not forward-auth. The redirect URI is
`https://tvtrack.<SERVICES_DOMAIN>/accounts/oidc/authelia/login/callback/`,
with PKCE and `client_secret_post`. `SOCIALACCOUNT_PROVIDERS` contains the
client secret and lives in the `yamtrack-secrets` Secret. OIDC auto-provisions
Yamtrack users on first login. `SOCIALACCOUNT_ONLY` hides the local forms, but
the local signup/login URLs still exist; the edge rules put
`/accounts/signup` and `/accounts/login` behind `forwardauth-authelia`, while
the `/accounts/oidc/...` callback flow stays on the native route. Do not move
forward-auth onto the whole app route.

Jellyfin reports playback through its official Webhooks plugin. Point the
per-user webhook at the internal Service, for example
`http://yamtrack.apps.svc.cluster.local/integrations/webhook/jellyfin/<token>`.
The token in the path identifies the Yamtrack user; the ingress policy allows
only Jellyfin and the edge/probe path to reach the pod, and the public route
does not bypass Yamtrack authentication for webhooks. Add
`yamtrack.apps.svc.cluster.local` to `ALLOWED_HOSTS` for that internal URL.

Notifications use Apprise. Configure each user with the same ntfy server,
topic and write credential already used by Jellyfin; no new topic is created
and no notification credentials live in git.

### D4TA (multi-module suite)

D4TA is one suite with one chart, one host and one private config checkout. The
internal modules talk over the Service; the public hostname carries the dashboard
and module routes. Do not split it into per-module hosts or deployment names.

The edge route is `edge.routes.data` in `targets/srv0/chart/values.yaml`.
Keep `d4ta.ingress.enabled: false`; `d4ta.ingress.host` is still consumed for the
suite's `PUBLIC_URL`, and validation checks it matches `data.<SERVICES_DOMAIN>`.

#### D4TA proxy support

D4TA's chart takes opt-in proxy values. Modules that only fetch known metadata use
the strict `:3128` listener; modules and browsers that can fetch arbitrary user
URLs use the broad `:3129` listener; a module whose client ignores proxy
environment variables stays direct. The module list and listener ACLs live in the
values and `targets/srv0/chart/templates/base/network/egress-proxy-env.yaml`; the chart does not create the proxy ConfigMaps.

### Frigate model

`yolov9-t-320.onnx` is the YOLOv9-t model exported at 320x320 for the Frigate
ROCm/ONNX detector. Source weights:
<https://github.com/WongKinYiu/yolov9/releases/download/v0.1/yolov9-t-converted.pt>.
Build it with the Frigate object-detector Dockerfile using `MODEL_SIZE=t` and
`IMG_SIZE=320`; expected graph: input `float32` NCHW `[1, 3, 320, 320]`
(`images`), output `float32` `[1, 84, 2100]` (`output0`), IR 10 / opset 18.
SHA-256:
`1faaa8baafd9b9075f700e589701ca004f2d9fb98b2138fb2d778607a7783fbb`.

The file is not committed. It is published as the `frigate-model-v1` GitHub
Release asset and fetched into the frigate-config PVC by the `ensure-model`
initContainer in `targets/srv0/chart/templates/apps/frigate.yaml`, which verifies
the SHA-256 before Frigate starts. A local copy under `targets/srv0/assets/*.onnx`
is gitignored.

### Frigate cameras

`frigate.additionalConfig` in
`targets/srv0/config_template/values.yaml` holds the machine-specific go2rtc
streams and camera definitions. Camera source examples:

- **LAN IP camera over RTSP** (most common): add `inputs` entries for `rtsp://user:password@<LAN_IP>:554/stream1` with `detect` and `record` roles, then set `detect` width/height/fps and optional per-camera `record.detections.retain`.
- **USB camera on the Frigate node**: Frigate is unprivileged and only receives the `/dev/dri` render node from the generic-device-plugin, so add the `/dev/video*` node to the plugin config and request it as a resource first. Use `/dev/video0` as the input (detect role).
- **HTTP/MJPEG source** (old webcams, some NVRs): use `http://<LAN_IP>/cgi-bin/video.cgi?type=mjpeg` with the `detect` role.
- **Camera behind an exotic source via go2rtc restream**: add the source under `go2rtc.streams` (e.g. `backyard: rtsp://...`) and consume `rtsp://127.0.0.1:8554/backyard` in the camera with `detect` and `record` roles.

Use `{FRIGATE_*}` tokens in this config; Frigate substitutes them at runtime.
GUI config-editor changes do not survive restarts — copy them back into
`config/srv0/values.yaml`.
