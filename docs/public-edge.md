# Public edge and security

Two Traefik instances and two security stacks, each responsible for the traffic that
terminates on its host.

## vps0 — public entry point

`targets/vps0/compose/compose.yaml` runs Traefik with:

- entrypoints `web` (:80), `websecure` (:443), `rtmp` (:1935)
- ACME via TLS-ALPN-01; no HTTP challenge interception, so `srv0`'s cert-manager
  HTTP-01 challenges can pass through the tunnel
- Docker provider on a socket proxy (`dockerproxy`)
- no Cloudflare `X-Forwarded-For` trust; all vps0 hostnames are DNS-only today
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

`srv0` runs a self-managed Traefik in the `edge` namespace with three listeners:

| Listener | Port | Use |
|---|---|---|
| `web` | 80 | HTTP redirect / ACME |
| `websecure` | 443 | LAN and VPN clients |
| `websecure-proxy` | 8443 | public-exposure tunnel only |

The K3s Traefik addon is disabled. `srv0-base` owns the pinned `traefik` chart
HelmChart CR and installs it into `edge`; `srv0-edge` owns the routing layer.
The upstream chart's `crds/` installs the CRDs and
`scripts/apply-traefik-crds.sh` updates them on a chart bump. Traefik has one
namespaced Role/RoleBinding. The CRD and
Ingress providers watch only `edge`, with `disableClusterScopeResources` and
`allowExternalNameServices`; there is no ClusterRole and no base/apps Secret
access. The HTTP-01 solver Ingress is in `edge`, so cert-manager still works.

The routing inventory is one map in `targets/srv0/k3s-edge/values.yaml`:

```yaml
EDGE_ROUTES:
  tv:
    exposure: public
    service: {name: jellyfin, namespace: apps, port: 8096}
    middlewares: [crowdsec-bouncer, jellyfin-ratelimit]
```

The generator produces:

- the `edge-tls` SANs from the map keys;
- one `IngressRoute` per host in `edge`;
- one `ExternalName` Service per upstream (`<namespace>-<name>`) in `edge`, which
  keeps the real workload Services in `base`/`apps`.

`edge-tls` is one exact-SAN certificate, attached through each IngressRoute to both
secure listeners. There are no wildcards and no per-app certificates. Private
whole-app routes (`exposure: private`) are attached only to `websecure` and carry
the `private-access` middleware (`ipAllowList` for `LAN_CIDR` + the VPN subnet).
Public routes attach both listeners. The chart renders the certificate SANs, all
`IngressRoute`s and the ExternalName aliases from this map; review the rendered
diff when the map changes. Traefik's namespaced Role and provider scope are fixed
in the chart, not per route.

`EDGE_ROUTES` is the only hostname inventory. There is no separate
`PUBLIC_HOSTS`/`PRIVATE_HOSTS` list and no Gateway/HTTPRoute object. `api@internal`
is special-cased for the Traefik dashboard; Plik gets the `web` listener. The D4TA
route comes from `EDGE_ROUTES.data`; `d4ta.ingress.enabled` stays false, and
`d4ta.ingress.host` remains only for the suite's `PUBLIC_URL`.

## Authentication and access control

- **Authelia** guards the routes that need SSO. On `srv0`, the deployment, Postgres,
  Redis, OIDC clients, and the final admin catch-all are in the chart; deployment
  group/user rules come from `AUTHELIA_ACCESS_CONTROL_RULES` in
  `config/srv0/values.yaml`.
- On `vps0`, structural bypasses live in the chart and deployment-specific rules live
  in `config/vps0/authelia/access_control.yml`, rendered by
  `scripts/render-vps0-authelia.sh`.
- Some routes deliberately have **no** Authelia forward-auth filter; they rely on
  their own auth. `EDGE_ROUTES.exposure` and the route rules decide which ones stay
  LAN/VPN-only.
- Do not put Authelia forward-auth in front of an app that already authenticates
  with HTTP Basic Auth over the same `Authorization` header. Authelia treats that
  header as its own credential and can reject the request or redirect XHR calls to
  the portal; the app loads but its API writes fail. Use an app-specific
  forward-auth sidecar or app-native auth instead. The retired Owncast setup is the
  documented example: [Owncast stays retired](decisions.md#owncast-stays-retired).
- Apps that use OIDC can use Authelia as the provider instead of forward-auth. The
  app-specific username mapping lives with the app's notes.
- **CrowdSec** runs on `vps0` and `srv0`; the srv0 chart includes the LAPI, agent,
  AppSec, and a cert-roll CronJob whose Role can read only the five cert Secrets
  and patch the four CrowdSec workloads. Its CA (`crowdsec-pki.yaml`) is a long-lived
  trust anchor so only the 90-day leaves rotate. Do not add personal group names
  to charts.
- **AppSec and upload endpoints** — AppSec parses JSON bodies into WAF arguments
  and, since CrowdSec v1.8.3 (Coraza 3.8), drops bodies over `SecArgumentsLimit`
  (default 1000) as `too_many_args`. The bouncer sends up to 10 MiB of each body.
  `crowdsec-bouncer-no-appsec` keeps the LAPI/IP decisions without AppSec and is
  used only for `EDGE_ROUTES.data`'s `/flow/tasks/api/upload` rule, where D4TA
  FL0W accepts raw multi-MB exports. Add a similarly path-scoped rule if another
  body-heavy upload endpoint trips the limit; do not use a host-wide exclusion.
- **Falco** and **OpenCanary** are separate detection systems, documented in
  [Observability](observability.md#falco-and-opencanary).
- **Rate limits** — Traefik per-IP limits protect the Authelia `/api` paths
  (20/s, burst 60), `ntfy` (20/s, burst 50), and the admin dashboards (20/s,
  burst 50). Authelia `/static` assets are exempt because the SPA loads many
  hashed chunks on first paint. They are defined in `rate-limits.yaml` and
  complement CrowdSec and Authelia regulation.

## Adding a public app

1. Deploy the workload with a Service in `apps` (or `base`).
2. Add one entry to `EDGE_ROUTES` in `targets/srv0/k3s-edge/values.yaml`:
   `exposure: public`, the `service` name/namespace/port, and the middlewares.
   Add path-specific `rules` only when the app needs them.
3. If the app lives on `vps0`, add its Traefik labels under the right domain.
4. Choose auth: Authelia forward-auth, app-native auth, or private-only.
5. Run `bash scripts/validate.sh srv0` (and `vps0` if touched).
6. Deploy `srv0-edge`; the next `edge-tls` issuance covers the new SAN.

For private-only names, set `exposure: private`; the generator attaches the route
only to `websecure` and adds `private-access`. For a private path on a public host,
set `private: true` on that rule. The current private names are the map entries
with `exposure: private`, not a list in this page.
