# Public edge and security

Two Traefik instances and two security stacks, each responsible for the traffic that
terminates on its host.

## vps0 — public entry point

`targets/vps0/compose/compose.yaml` runs Traefik with:

- entrypoints `web` (:80), `websecure` (:443), `rtmp` (:1935)
- ACME via TLS-ALPN-01; no HTTP challenge interception, so `srv0`'s cert-manager
  HTTP-01 challenges can pass through the tunnel
- Docker provider on a socket proxy (`dockerproxy`)
- Cloudflare `X-Forwarded-For` trust, retained for any host that is proxied; all
  vps0 hostnames are DNS-only today
- a catch-all HTTP → HTTPS redirect

Middlewares (file provider):

- `authelia` — forward-auth to `auth.<CLOUD_SERVICES_DOMAIN>`
- `crowdsec-bouncer` — stream mode against the local CrowdSec LAPI + AppSec
- `geoblock` — country allowlist via `get.geojs.io`
- `public-exposure` TCP router — `HostSNI(home.*)` to `10.99.0.2:8443` with
  PROXY protocol

`traefik-logrotate` caps the access log that CrowdSec reads. Public app hostnames are
defined by the Compose labels under `CLOUD_SERVICES_DOMAIN` / `BASE_SERVICES_DOMAIN`.

## srv0 — private origin and public tunnel target

`srv0` runs the K3s Traefik DaemonSet with three listeners:

| Listener | Port | Use |
|---|---|---|
| `web` | 80 | HTTP redirect / ACME |
| `websecure` | 443 | LAN and VPN clients |
| `websecure-proxy` | 8443 | public-exposure tunnel only |

Gateway API is the routing layer: one `Gateway/srv0` in `base`, with `HTTPRoute`s in
the `base` namespace. There is one shared certificate:

- `edge-tls` — every hostname in `PUBLIC_HOSTS` + `PRIVATE_HOSTS`; attached to both
  `websecure` and `websecure-proxy`

Exact SANs, no wildcards and no per-app certificates. The certificate no longer
distinguishes public from private. Private whole-app routes are attached only to
`websecure` and carry the `private-access` middleware (`ipAllowList` for `LAN_CIDR` +
the VPN subnet); public routes attach both listeners. `validate.sh` checks route/SAN
drift, the public/private host lists, listener attachment, the private middleware, and
Gateway certificate references.

`PUBLIC_HOSTS`/`PRIVATE_HOSTS` are still the intent source: the certificate is their
union, while `PRIVATE_HOSTS` tells validation which routes must stay off the public
listener and carry `private-access`.

## Authentication and access control

- **Authelia** guards the routes that need SSO. On `srv0`, the deployment, Postgres,
  Redis, OIDC clients, and the final admin catch-all are in the chart; deployment
  group/user rules come from `AUTHELIA_ACCESS_CONTROL_RULES` in
  `config/srv0/values.yaml`.
- On `vps0`, structural bypasses live in the chart and deployment-specific rules live
  in `config/vps0/authelia/access_control.yml`, rendered by
  `scripts/render-vps0-authelia.sh`.
- The [user-facing apps](apps.md#user-facing-apps) deliberately have **no**
  Authelia forward-auth filter; they rely on their own auth. Home Assistant is
  LAN/VPN-only; `BOOTSTRAP_PRIVATE_APPS` keeps the other five LAN/VPN-only during
  first boot.
- **Nextcloud OIDC** — Nextcloud is an Authelia OIDC client, not a forward-auth
  route. The chart seeds `user_oidc` and defaults the login page to Authelia; the
  local admin fallback is `/login?direct=1`. `NEXTCLOUD_ADMIN_USER` must match an
  Authelia username because `preferred_username` becomes the Nextcloud UID.
- **CrowdSec** runs on `vps0` and `srv0`; the srv0 chart includes the LAPI, agent,
  AppSec, and a cert-roll CronJob whose Role can read only the five cert Secrets
  and patch the four CrowdSec workloads. Its CA (`crowdsec-pki.yaml`) is a long-lived
  trust anchor so only the 90-day leaves rotate. Do not add personal group names
  to charts.
- **Falco** and **OpenCanary** are separate detection systems, documented in
  [Observability](observability.md#falco-and-opencanary).
- **Rate limits** — Traefik per-IP limits protect the Authelia `/api` paths
  (20/s, burst 60), `ntfy` (20/s, burst 50), and the admin dashboards (20/s,
  burst 50). Authelia `/static` assets are exempt because the SPA loads many
  hashed chunks on first paint. They are defined in `rate-limits.yaml` and
  complement CrowdSec and Authelia regulation.

## Adding a public app

1. Deploy the workload with a Service and an `HTTPRoute` in `base`.
2. Add the host label to `PUBLIC_HOSTS` in `config/srv0/values.yaml`.
3. If the app lives on `vps0`, add its Traefik labels under the right domain.
4. Choose auth: Authelia forward-auth, app-native auth, or private-only.
5. Run `bash scripts/validate.sh srv0` (and `vps0` if touched).
6. Re-issue `edge-tls` via the next `srv0-base` deploy; verify the certificate
   covers the new SAN.

For private-only names, add to `PRIVATE_HOSTS` instead, keep the route off
`websecure-proxy`, and add `private-access` as the first route filter. Headlamp
(`k8s`), FileBrowser (`files`) and Home Assistant (`ha`) are the current private
routes.
