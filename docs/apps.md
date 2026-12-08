# Apps

All app workloads are listed here so the platform layers stay separate from the
inventory.

## srv0 (K3s)

| Area | Apps | Exposure |
|---|---|---|
| Personal | Home Assistant (`ha`), Immich (`immich`), Jellyfin (`tv`), Linkwarden (`links`), Navidrome (`music`), Nextcloud (`nextcloud`), Opodsync (`opodsync`) | HA is LAN/VPN-only; the rest are public + LAN/VPN. No Authelia forward-auth. |
| Media | Frigate (`frigate`), Mosquitto, go2rtc consumer | Public/private as configured |
| *arr stack | Prowlarr, qBittorrent, Radarr, Sonarr, Seerr, Flaresolverr | Public with app auth; qBittorrent has its own WireGuard sidecar |
| Reading/files | FreshRSS (`rss`), FileBrowser (`files`), Plik (`send`) | `files` is private-only |
| AI/tools | Open WebUI (`gpt`), llama.cpp endpoint (`models`) | App auth / Authelia; `models` forwards to bigpc. Open WebUI is the egress-proxy canary. |
| D4TA | Dashboard + D$CPLN, W@TXT, FL0W, TAG5, Lockdown | `data.<SERVICES_DOMAIN>` |
| Tracking | FMD (`fmd`), FMD Stats (`fmdstats`) | Public |
| Support | Syncthing, ntfy, Headlamp (private-only), Grafana, CrowdSec UI, Logtfy, Renovate, observability | See the linked pages |

### User-facing apps

Home Assistant (`ha`) is LAN/VPN-only. The other five user-facing apps (Immich,
Jellyfin, Linkwarden, Navidrome, Opodsync) are public and deliberately rely on their
own auth. `BOOTSTRAP_PRIVATE_APPS` keeps those five LAN/VPN-only during first boot.

### Nextcloud OIDC

Nextcloud has no forward-auth either, but uses Authelia as its OIDC provider through
`user_oidc`. Its login page defaults to Authelia; the local admin password remains a
break-glass fallback at `/login?direct=1`. The `nextcloud-oidc-seed` Helm hook
installs/enables `user_oidc`, sets Nextcloud's PHP proxy, and upserts the provider on
every deploy, so there are no UI or `occ` setup steps.

`NEXTCLOUD_ADMIN_USER` must match an Authelia username: the provider maps
`preferred_username` to the Nextcloud UID, and the OIDC login attaches to that existing
local admin account (files, shares, calendars and app passwords stay intact). Other
Authelia users are auto-provisioned as normal Nextcloud users on first login. Authelia
groups are **not** synced to Nextcloud; additional Nextcloud admins must be promoted in
Nextcloud.

### D4TA (multi-module suite)

D4TA is the current multi-module suite: one host, one config checkout.
`data.<SERVICES_DOMAIN>` serves the dashboard and all modules
(`/dscpln`, `/watxt`, `/flow`, `/tags`, `/lockdown`). The internal `/api/notify`
endpoint is edge-gated with `private-access`; the modules call `d4ta-home` over the
Service directly. The app repo publishes the `d4ta-*` images and a standalone Helm
chart; `srv0-apps` consumes it as an OCI dependency. The private config is one
`d4ta-config` checkout at `D4TA_CONFIG_PATH`; do not reintroduce the old per-app
hosts/deployment names.

TAG5 keeps its SQLite index on the local data claim. Chart `0.1.6+` runs a
`prepare-data` init that sets btrfs `NOCOW` on that directory and migrates an
existing `tags.db` once; without it, 4K SQLite page writes rewrite 128K
compressed extents. The media mount stays compressed. `tags.prepareData.noCow`
defaults to `require`; `auto` and `skip` are emergency escapes.

### D4TA proxy support

D4TA chart `0.1.5+` has opt-in `proxy` values. Infra enables them:

- `home`, `dscpln`, and `watxt` use the strict `:3128` listener.
- `flow` and its Selenium browser use the broad `:3129` listener because tasks
  and pipelines can fetch arbitrary user-configured URLs.
- `tags` stays direct because TAG5's `web-push` uses Node `https.request`, which
  ignores `NODE_USE_ENV_PROXY`; proxying it needs an app-level proxy agent.
- Each proxied module gets `envFrom` from
  `egress-proxy-env`/`egress-proxy-broad-env`, the `egress-proxy: "true"` pod
  label, and `NODE_USE_ENV_PROXY=1`.
- The Selenium sidecar gets `SE_BROWSER_ARGS_PROXY` and
  `SE_BROWSER_ARGS_PROXY_BYPASS` so Chromium uses the broad proxy.
- The shared `NO_PROXY` covers cluster and LAN services; `*.home.imranr.dev`
  goes through the proxy and is allowed on the strict listener.

The chart does not create the ConfigMaps; Infra does. If a new module is added,
add it to `d4ta.proxy.modules` and to the strict listener's ACL when its
dependencies are known. Do not edit the vendored `charts/d4ta` directory.

## vps0 (Compose)

| App | Exposure |
|---|---|
| Obtainium Apps | `apps.obtainium.<BASE_SERVICES_DOMAIN>` |
| MeTube | `ytdl.<CLOUD_SERVICES_DOMAIN>` |
| IKOM | `ikom.<CLOUD_SERVICES_DOMAIN>` (redirects from the base domain) |
| Attention Game | `attentiongame.<CLOUD_SERVICES_DOMAIN>` |
| Our Times | `times.<CLOUD_SERVICES_DOMAIN>` |
| Sale site | `sale`, `home.sale`, `tech.sale` |
| Owncast + auth | `owncast.<CLOUD_SERVICES_DOMAIN>` |
| PixelNtfy | `pixelntfy.<CLOUD_SERVICES_DOMAIN>` |
| ISBN Lookup | `isbn.<CLOUD_SERVICES_DOMAIN>` |
| Plausible analytics | `plausible.<BASE_SERVICES_DOMAIN>` |
| Shlink + web client | `ln.<BASE_SERVICES_DOMAIN>`, `ui.ln.<CLOUD_SERVICES_DOMAIN>` |
| sb25 | private app from `compose.private.yaml` |
| D4TA agent | host-network archive agent, `:8788` |

## Satellites

- **bigpc**: llama.cpp ROCm router on `:8080` (reached through the srv0
  `models.<SERVICES_DOMAIN>` route), D4TA Wine game-save agent on `:8788`, Syncthing.
- **pc**: llama.cpp SYCL router loopback `127.0.0.1:18080`, Syncthing. ComfyUI is
  committed but commented out; see below.
- **rpi**: go2rtc RTSP `:8554`, loopback UI `127.0.0.1:1984`, consumed by Frigate.

## Backup labels

The label/exclusion mechanics live in [Platform: storage](platform.md#storage).
Frigate recordings and other replaceable bulk media are deliberately not labelled.

## Adding an app

1. Prefer an official upstream chart or `bjw-s/app-template` for a simple app; add a
   Deployment/StatefulSet template only for a workload that cannot be expressed
   through those. Use `targets/srv0/k3s-apps/templates/arr-apps.yaml` and
   `simple-apps.yaml` as the contract examples. Keep credentials in a raw Secret in
   the outer chart and reference them with `valueFrom.secretKeyRef`; never put
   secret values in HelmChart `valuesContent`. Or add a Compose service in the
   target's `compose.yaml`.
2. Pick resources from the tier ladder and request hardware via
   `infra.local/*` if needed.
3. Add ingress and edge exposure per
   [Public edge: adding a public app](public-edge.md#adding-a-public-app).
4. Add NetworkPolicies for pod-to-pod access.
5. Set the pod security baseline: no service-account token unless the app calls the
   API, `allowPrivilegeEscalation: false`, drop `ALL` capabilities with explicit
   adds, and `RuntimeDefault` seccomp. `validate.sh` checks native workloads.
6. Decide egress: direct internet, strict proxy, or broad proxy. Native strict
   apps use `envFrom: egress-proxy-env`; broad apps use
   `egress-proxy-broad-env`. Chart workloads get the same values through their
   env fields. Label the pod `egress-proxy: "true"` only when it is ready to lose
   direct egress. `bash scripts/egress-report.sh 24h` shows what it uses.
7. Label persistent app state `auto-backup: "true"` and exclude rebuildable caches.
8. Pin images by immutable tag/digest; let Renovate manage upgrades.
9. Run `bash scripts/validate.sh <target>` and deploy through
   [Operations: deploy](operations.md#deploy).

## Frigate model

Frigate downloads `yolov9-t-320.onnx` from the `frigate-model-v1` GitHub Release at pod
start, verifies its SHA-256, and caches it on the config PVC. The build recipe lives
in `targets/srv0/assets/README.md`. The ONNX file itself is gitignored.

## Optional ComfyUI on pc

The ComfyUI service is intentionally kept commented out in
`targets/pc/compose/compose.yaml`. If enabled, it uses the Intel Arc iGPU, exposes
`127.0.0.1:8188`, and stores models/state under `~/ai/comfyui`. It is not part of the
current running set.
