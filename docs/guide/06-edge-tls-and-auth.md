# Edge, TLS, and auth

**Goal of this chapter:** understand how requests are routed, encrypted,
authenticated, and filtered at both edges. **Time:** about 8 minutes.

## Why two Traefik instances?

**`vps0`** has the public IP and terminates TLS for its own apps with per-host
Let's Encrypt certificates. It applies its own Authelia/CrowdSec/geoblock
stack. It does **not** decrypt `home.*`: those connections are passed through
raw to `srv0`.

**`srv0`** is the private origin. It owns `home.*` hostnames and the single
exact-SAN `edge-tls` certificate, terminates TLS, and decides which routes are
public or LAN/VPN-only. It has its own Authelia/CrowdSec/geoblock stack.

The duplication is deliberate: each host remains independently defensible, and
`srv0` stays usable from LAN/VPN if `vps0` changes or is unavailable.

| Listener | Host:Port | Who can reach it | Purpose |
|---|---|---|---|
| `web` | vps0 :80 | Internet | HTTP→HTTPS redirect; `home.*` HTTP passthrough for ACME |
| `websecure` | vps0 :443 | Internet | TLS termination for vps0 apps; raw TLS passthrough for `home.*` |
| `web` | srv0 :80 hostPort | Cluster pods, LAN, VPN, hub | HTTP→HTTPS; cert-manager HTTP-01 solver |
| `websecure` | srv0 :443 hostPort | Cluster pods, LAN, VPN | LAN/VPN routes (public and private) |
| `websecure-proxy` | srv0 :8443 hostPort | Hub `10.99.0.1` only | Public `home.*` traffic via the tunnel; expects PROXY v2 |

## Concepts in plain English

- **TLS termination vs passthrough:** termination decrypts HTTPS so the proxy
  can route/inspect/auth it; passthrough forwards encrypted bytes so the final
  server still owns the certificate and policy.
- **PROXY protocol:** carries the original browser IP across a TCP passthrough,
  so srv0 can still apply IP allowlists and CrowdSec.
- **SNI / Host matching:** TLS passthrough can route on the SNI hostname before
  decryption; normal HTTP routing happens after TLS termination.
- **Forward-auth vs OIDC:** forward-auth asks Authelia before every request
  reaches the app; OIDC lets an app log the user in directly using Authelia as
  the identity provider. Some apps use their own login instead (see accepted
  risk AR-14).
- **Middleware:** Traefik's per-route request filters/plugins (auth, geoblock,
  CrowdSec, rate limits, headers).

## vps0 — the public edge

`targets/vps0/compose/compose.edge.yaml` runs Traefik on `vps0` with:

- a Docker provider behind a read-only socket proxy, with pinned container IP
  for the hub that the iptables rules match;
- ACME via TLS-ALPN-01 for its own apps, so it does not intercept `srv0`'s
  HTTP-01 challenges;
- file-provided middlewares: `authelia` (forward-auth), `crowdsec-bouncer`
  (stream mode + AppSec), `geoblock`, and a catch-all HTTP→HTTPS redirect;
- a TCP router for `home.*` that passes raw TLS to `10.99.0.2:8443` with PROXY
  protocol, and an HTTP passthrough for ACME;
- access-log rotation that limits the log CrowdSec reads.

Public apps are defined by Compose labels under the vps0 domains. Apps with
their own auth (or authenticated separately) do not all get Authelia; check the
actual labels and the accepted-risk register before assuming a public app is
forward-authed. Private apps on `srv0` never reach vps0's public routes.

## srv0 — the private origin

The K3s Traefik addon is disabled; the `srv0` chart installs a pinned Traefik
HelmChart into the **`edge` namespace**. Traefik has one namespaced
Role/RoleBinding, no ClusterRole, and its CRD/Ingress providers watch only
`edge`. It reaches application Services through `ExternalName` aliases in
`edge`, so it never needs to read Secrets in `base`/`apps`.

Why the `edge` namespace exists: earlier, the Gateway API provider required a
ClusterRole with cluster-wide Secret read, and scoping attempts failed. Moving
Traefik and its routes/certificate into `edge` made namespaced RBAC and
`edge`-only providers possible. The residual risk is recorded as AR-16:
Traefik can read Secrets in `edge` (only `edge-tls` and temporary cert-manager
material should be there). Never put application Secrets or non-cert workloads
in `edge`. See [decision 0006](../decisions/0006-edge-namespace-and-namespaced-traefik.md).

### `edge.routes`: one hostname map

`targets/srv0/chart/values.yaml`'s `edge.routes` map is the **only** srv0
hostname inventory. Each entry sets:

- `exposure: public` or `exposure: private`;
- the upstream `service` name/namespace/port (or an internal Traefik service);
- the `middlewares` list;
- optional path-specific `rules` (service override, middlewares, `private: true`,
  `proxy: true`, `pathType`).

The generator produces the exact-SAN `edge-tls` certificate, one `IngressRoute`
per host in `edge`, and one `ExternalName` Service per upstream. Public routes
attach both secure listeners. Private whole-app routes attach only to
`websecure` and get `private-access` (LAN CIDR + VPN subnet). `private: true`
on a path rule prepends the same allowlist to a public host.

Middleware order matters and is authoritative in `edge.routes`; do not copy a
route list elsewhere. Available building blocks include `crowdsec-bouncer`,
`crowdsec-bouncer-no-appsec` (used only for D4TA FL0W large uploads),
`geoblock`, `forwardauth-authelia`, `admin-ratelimit`, `auth-ratelimit`,
`ntfy-ratelimit`, and `local-no-store`.
Add a new domain/hostname here, not in a per-app route file.

TLS: `edge-certs.yaml` creates `edge-tls` via cert-manager HTTP-01. New SANs
issue on the next `srv0` deploy after `edge.routes` changes. The HTTP-01 solver
Ingress lives in `edge` so the namespaced Ingress provider can serve it. Do not
use wildcards or per-app certificates.

Traefik CRDs: the upstream chart's `crds/` installs them on first install, but
Helm does not upgrade CRDs on chart upgrades. `scripts/apply-traefik-crds.sh`
renders the pinned version and applies only its CRDs server-side; run it before
a Traefik bump. The repo keeps no CRD copy. See
[decision 0007](../decisions/0007-edge-routes-tls-and-traefik-crds.md).

## Authentication and access control

There are three auth styles:

1. **Authelia forward-auth** — the proxy redirects/validates before the app;
   used for admin dashboards and most internal UIs.
2. **App-native auth / OIDC** — the app handles login, optionally using Authelia
   as its OIDC provider. Public apps without forward-auth are listed in AR-14
   (and some public vps0 apps also authenticate themselves).
3. **Private-only + `private-access`** — source-IP allowlist, optionally combined
   with one of the above.

Authelia access control is dual-source: structural bypasses/catch-all rules
live in charts; personal group/user rules live in `config/` (srv0) or
`config/vps0/authelia/` (rendered by `targets/vps0/authelia/render.sh`). Never
add personal group names to charts. Do not put Authelia forward-auth in front
of an app that uses HTTP Basic Auth over the same `Authorization` header; use
app-native auth or a sidecar.

Nextcloud uses OIDC through a chart seed hook, not forward-auth; `nextcloud.adminUser`
must match an Authelia username. Do not configure the provider in the UI.
Immich and Open WebUI also have declarative OIDC/group-mapping contracts; see
[Apps reference](../reference/apps.md).

## Edge security controls

- **Geoblock:** country allowlist plugin on both edges; local/LAN requests are
  allowed. Its config subset lives in config values and must stay valid YAML.
- **CrowdSec:** vps0 runs LAPI/agent/AppSec in Compose; srv0 runs LAPI, agent
  DaemonSet, AppSec, and a separate Web UI in `platform`. The srv0 bouncer uses
  TLS LAPI and AppSec; a long-lived CA plus a scoped cert-roll CronJob rotates
  leaves. `crowdsec-bouncer-no-appsec` is used only on the D4TA FL0W upload
  path to avoid AppSec dropping large JSON bodies; never add a host-wide AppSec
  exclusion.
- **Rate limits:** per-IP Traefik limits protect Authelia API, ntfy,
  CrowdSec/Traefik admin dashboards; they complement CrowdSec/Authelia
  regulation, not replace it. Grafana and Jellyfin are exempt so cold web UI
  asset/API bursts cannot return 429; Grafana remains behind CrowdSec, geoblock,
  and forward-auth, Jellyfin behind CrowdSec and its app authentication.
- **Headers/HSTS:** `hsts` and `local-no-store` middlewares are
  defined in `edge`; follow the names used in `edge.routes`.

## End-to-end examples

- **`https://grafana.<SERVICES_DOMAIN>/`:** browser → vps0 TLS passthrough →
  tunnel → srv0 `websecure-proxy` → terminate `edge-tls` → route `grafana` →
  CrowdSec/geoblock/Authelia → ExternalName → Grafana Service.
- **`https://home.<SERVICES_DOMAIN>` LAN/VPN:** client reaches srv0 `websecure`
  directly; private routes require `private-access`; public routes also work
  here.
- **ACME issuance for srv0:** cert-manager creates an HTTP-01 solver Ingress in
  `edge`; vps0 passes `home.*` HTTP through to srv0:80; the solver answers.

## Troubleshooting pointers

- **LAN/VPN 403:** check the route's `private-access` ranges and that the host
  is attached to `websecure`.
- **Public 404/502:** check `websecure-proxy` attachment, PROXY trust from
  `10.99.0.1/32`, route/alias generation, and app Service readiness.
- **Certificate not ready:** check `edge.routes` SANs, solver Ingress/policy,
  and the HTTP passthrough at vps0. The next `srv0` deploy triggers issuance.
- **Auth loop/conflict:** check Authelia rule ordering, forward-auth vs OIDC,
  and Basic Auth conflicts.
- **CrowdSec false block:** use the scoped exception/whitelist process; keep
  AppSec exceptions path-scoped.

### Why it is built this way

- **Two edges:** independent public and private security stacks; see
  [decision 0005](../decisions/0005-two-traefik-edges.md).
- **Namespaced `edge`:** the Gateway API provider's cluster-wide Secret read
  forced a redesign; namespaced RBAC and `edge`-only providers closed it. See
  [decision 0006](../decisions/0006-edge-namespace-and-namespaced-traefik.md).
- **One route map + IngressRoute:** Traefik-specific middlewares do not map
  one-to-one to Gateway API, and a single exact-SAN certificate avoids
  per-app cert sprawl. Helm doesn't upgrade CRDs, so the CRD helper exists. See
  [decision 0007](../decisions/0007-edge-routes-tls-and-traefik-crds.md).
- **Dual-source Authelia:** structural policy stays reviewable in charts while
  personal rules stay out of Git; see
  [decision 0009](../decisions/0009-authelia-dual-source.md).

---

**Previous:** [Tunnels and remote access](05-tunnels-and-remote-access.md) · **Next:** [Observability and alerting](07-observability-and-alerting.md)
