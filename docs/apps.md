# Apps

Apps are the changing layer above the infrastructure. This page covers the
deployment patterns, not an inventory; the charts and Compose files in `targets/`
are authoritative for the current set.

## Where apps run

- **`srv0` (K3s)** — most long-lived apps: media, photos, files, home automation,
  and other services. Examples include Immich, Jellyfin, Frigate, Home Assistant
  and Nextcloud; the chart values are the real list.
- **`vps0` (Compose)** — the public edge and the apps that terminate there.
  Examples include Plausible, Obtainium Apps and Uptime Kuma; “and other public
  apps” is the intended level of detail.
- **`bigpc` (Compose)** — local model inference via llama.cpp.
- **`pc` (Compose)** — Syncthing.
- **`deck` (Compose)** — Syncthing.
- **`rpi` (Compose)** — a camera stream feeding the NVR.

Apps change. Do not use this page as the inventory, and do not encode the current
set into infrastructure decisions unless the app has a special platform contract.

## Adding an app

1. Prefer an official upstream chart or `bjw-s/app-template`; use a native
   Deployment/StatefulSet only when the chart cannot express the workload. Keep
   credentials in a Secret in the outer chart and reference them with
   `valueFrom.secretKeyRef`; never put secret values in HelmChart `valuesContent`.
   Or add a Compose service in the target's `compose.yaml`.
2. Pick resources from the `infra.resources` tiers and request a device through
   `infra.local/*` if the workload needs one.
3. Add ingress and edge exposure per
   [Public edge: adding a public app](public-edge.md#adding-a-public-app).
4. Add NetworkPolicies for pod-to-pod access.
5. Keep the pod security baseline: no service-account token unless the app calls
   the API, `allowPrivilegeEscalation: false`, drop `ALL` capabilities with
   explicit adds, and `RuntimeDefault` seccomp. `validate.sh` checks native
   workloads.
6. Decide egress: direct internet, strict proxy, or broad proxy. Native strict
   apps use `envFrom: egress-proxy-env`; broad apps use
   `egress-proxy-broad-env`. Chart workloads get the same values through their
   env fields. Label the pod `egress-proxy: "true"` only when it is ready to lose
   direct egress. `bash scripts/egress-report.sh 24h` shows what it uses.
7. Label persistent app state `auto-backup: "true"` and exclude rebuildable
   caches.
8. Pin images by immutable tag/digest; let Renovate manage upgrades.
9. Run `bash scripts/validate.sh <target>` and deploy through
   [Operations: deploy](operations.md#deploy).

## Backup labels

The label/exclusion mechanics live in [Platform: storage](platform.md#storage).
Labelled PVCs are copied by the backup task; rebuildable caches and replaceable
bulk data stay out.

## Special cases

These are the app-level contracts that reach into the platform and are worth
keeping in the infra docs. Everything else belongs with the app's own chart or
Compose file.

### Nextcloud OIDC

Nextcloud uses Authelia as its OIDC provider through `user_oidc`; it is not a
forward-auth route. The chart's seed hook installs the pinned `user_oidc` release
(version + SHA-256 in `targets/srv0/k3s-apps/values.yaml`), sets Nextcloud's PHP
proxy settings, upserts the provider, defaults the login page to Authelia, and
syncs users/groups. `NEXTCLOUD_ADMIN_USER` must match an Authelia username because
the provider maps `preferred_username` to the Nextcloud UID. The hook maps Authelia
`admins` to the Nextcloud `admin` group and other groups by name (additive), and
resets the local admin password to `NEXTCLOUD_ADMIN_PASSWORD` if it has drifted, so
`/login?direct=1` remains a valid break-glass path.

### D4TA (multi-module suite)

D4TA is an example of a suite that ships as one chart, one host and one config
checkout. The internal modules talk over the Service; the public hostname carries
the dashboard and module routes. Do not split a suite like this into per-module
hosts or deployment names.

The edge route is `EDGE_ROUTES.data` in `targets/srv0/k3s-edge/values.yaml`.
Keep `d4ta.ingress.enabled: false`; `d4ta.ingress.host` is still consumed for the
suite's `PUBLIC_URL`, and validation checks it matches `data.<SERVICES_DOMAIN>`.

### D4TA proxy support

D4TA's chart takes opt-in proxy values. Modules that only fetch known metadata use
the strict `:3128` listener; modules and browsers that can fetch arbitrary user
URLs use the broad `:3129` listener; a module whose client ignores proxy
environment variables stays direct. The module list and listener ACLs live in the
values and `egress-proxy.yaml`; the chart does not create the proxy ConfigMaps.
