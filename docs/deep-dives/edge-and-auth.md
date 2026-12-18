# Edge routing and authentication

Back to [docs index](../README.md).

This page explains both Traefik edges: **vps0** is the public entry point that terminates TLS for its own apps and
passes `home.*` TLS through to the home server; **srv0** is the private origin that terminates `home.*` TLS, owns
its certificate, and enforces the LAN/VPN split plus its own Authelia/CrowdSec/geoblock stack.

## The one-sentence version

Every public request lands on vps0's Traefik; vps0 terminates TLS and applies its own auth/IPS for its apps, or
forwards raw TLS for `home.*` over the public-exposure tunnel to srv0's Traefik, which terminates TLS with the
single exact-SAN `edge-tls` certificate and chooses public vs LAN/VPN-only routes from `EDGE_ROUTES`.

```text
                 Internet
                    │ DNS *.<BASE_SERVICES_DOMAIN> / *.<SERVICES_DOMAIN> -> vps0
                    ▼
 ┌──────────── vps0 (Compose, public IP) ─────────────┐
 │ Traefik :443 ─ TLS termination + hsts/CrowdSec/    │
 │   │            geoblock/Authelia ─► apps           │
 │   └─ HostSNI(home.*) ─ raw TLS passthrough ───┐    │
 │ Authelia (forward-auth)  CrowdSec (LAPI/AppSec)│   │
 └────────────────────────────────────────────────┼───┘
                                                  │ PROXY v2 → 10.99.0.2:8443
                                                  ▼
                                  public-exposure WireGuard tunnel
                                  vps0 10.99.0.1 ↔ srv0 10.99.0.2
                                  (see public-exposure-tunnel.md)
                                                  │
                                                  ▼
 ┌──────────── srv0 (K3s, private origin) ───────────┐
 │ Traefik DaemonSet (edge): web :80 redirect/ACME,  │
 │   websecure :443 LAN+VPN, websecure-proxy :8443   │
 │   tunnel only (PROXY trusted from 10.99.0.1/32)   │
 │ edge-tls exact-SAN cert on both secure listeners  │
 │ EDGE_ROUTES: public → both listeners,             │
 │   private → websecure only + private-access       │
 │ geoblock/CrowdSec/Authelia → ExternalName → app   │
 │ Authelia (forward-auth + OIDC)  CrowdSec stack    │
 │ cert-manager: edge-tls via HTTP-01 via vps0:80    │
 └────────────────────────────────────────────────────┘
```

Placeholders: `<BASE_SERVICES_DOMAIN>` (`staging.example.org` in the vps0 template),
`<CLOUD_SERVICES_DOMAIN>` (`cloud.staging.example.org` there), and `<SERVICES_DOMAIN>` (`home.example.org` in the
srv0 template; srv0 hosts are `<key>.<SERVICES_DOMAIN>`). vps0's tunnel rules hardcode
`home.<BASE_SERVICES_DOMAIN>` and `*.home.<BASE_SERVICES_DOMAIN>`, so `<SERVICES_DOMAIN>` must sit under that
tree (typically `home.<BASE_SERVICES_DOMAIN>`). For WireGuard internals read
[Public-exposure tunnel](public-exposure-tunnel.md); for the user VPN (`10.100.0.0/24`) read
[Remote-access AmneziaWG VPN](remote-access-vpn.md).

## 1. Why two Traefik instances?

**vps0 (public edge)** has the public IP/DNS and per-host Let's Encrypt certs for vps0 apps
(`<host>.<CLOUD_SERVICES_DOMAIN>`, `<host>.<BASE_SERVICES_DOMAIN>`), runs public security controls, and owns the
tunnel endpoint; it never decrypts `home.*` and does not know srv0's routes. **srv0 (private origin)** is not
directly internet-reachable. It owns `home.*` hostnames and the single `edge-tls` cert. Public `home.*` arrives
only via the tunnel (`10.99.0.1` → `10.99.0.2:8443`); LAN/VPN clients reach the same Traefik directly on `:443`.
srv0 keeps working for LAN/VPN if vps0 changes and decides which hosts are public/private. Each host has its own
Authelia and CrowdSec; neither depends on the other's auth state.

| Listener | Host:Port | Who can reach it | Purpose |
|---|---|---|---|
| `web` | vps0 :80 | Internet (Docker publishes 80/443) | Catch-all HTTP→HTTPS redirect; `home.*` HTTP passthrough to srv0:80 |
| `websecure` | vps0 :443 | Internet | TLS termination for vps0 apps; TCP TLS passthrough for `home.*` to srv0:8443 |
| `web` | srv0 :80 hostPort | Cluster pods; LAN; VPN; hub `10.99.0.1` | HTTP→HTTPS redirect; cert-manager HTTP-01 solver |
| `websecure` | srv0 :443 hostPort | Cluster pods; LAN; VPN | LAN/VPN access to public and private routes |
| `websecure-proxy` | srv0 :8443 hostPort | Cluster pods; hub `10.99.0.1` only | Public `home.*`; expects PROXY v2 from `10.99.0.1/32` |

## 2. Concepts from scratch

- **Reverse proxy**: accepts client connections and forwards to upstreams, applying policies between. Traefik runs
  on both hosts.
- **TLS termination vs passthrough**: termination decrypts at the proxy so it can inspect Host/paths and run
  middlewares; passthrough forwards raw TLS for another server to terminate. vps0 terminates its apps' TLS but
  passes `home.*` raw so srv0 owns `edge-tls` and its own stack.
- **SNI / `HostSNI()`**: the TLS ClientHello carries the requested hostname in clear text (**Server Name
  Indication**); `HostSNI(...)` matches it in a TCP router without decrypting. HTTP `Host` is inside TLS, visible
  only after termination, so HTTP routers use `Host(...)`, `PathPrefix(...)`, `Path(...)`.
- **PROXY protocol v2**: a small binary header before the TLS bytes carrying the original client/destination
  IP/port. vps0 prepends it for `home.*`; srv0 trusts it only from `10.99.0.1/32`, recovering the real browser IP.
- **Certificates, SANs, ACME**: a cert binds a key to DNS names in its **Subject Alternative Name (SAN)** list; no
  wildcards — `edge-tls` lists every exact hostname from `EDGE_ROUTES`. **ACME** proves domain control: **HTTP-01**
  fetches `http://<host>/.well-known/acme-challenge/<token>` on port 80 (srv0 cert-manager, temporary solver
  Ingress); **TLS-ALPN-01** connects to port 443 with a special TLS ALPN protocol (vps0 Traefik, so it never
  intercepts port 80 and srv0 HTTP-01 passes through); **DNS-01** is unused (cert-manager supports HTTP-01/DNS-01,
  not TLS-ALPN-01).
- **Forward-auth vs OIDC**: forward-auth asks Authelia about each request and copies identity headers
  (`Remote-User`, etc.) to an app that does no login; OIDC makes the app itself a client that redirects to
  Authelia, exchanges an authorization code for tokens, and keeps its own session.
- **IngressRoute / ExternalName Service**: an IngressRoute is a Traefik CRD (`traefik.io/v1alpha1`) selecting
  entrypoints, match rules, ordered middlewares, backend Service, and TLS Secret; standard Ingress is used on srv0
  only for cert-manager's solver. An ExternalName Service is a DNS alias (`<svc>.<ns>.svc.cluster.local`) with no
  pods; the edge chart emits one in `edge` per upstream so namespaced Traefik reaches `base`/`apps` Services
  without cross-namespace RBAC (needs `allowExternalNameServices: true`).
- **Middleware ordering**: Traefik runs a router's middleware list in order, each wrapping the next; earlier
  rejection short-circuits later ones; `private-access` is prepended to run first. `priority` chooses the *router*;
  middleware order chooses the *pipeline*. Entrypoint middleware (HSTS) wraps every router on the listener.

## 3. vps0 Traefik — the public edge

All in `targets/vps0/compose/compose.yaml` (deployed with `config/vps0/compose.env` and `config/vps0/authelia/`;
never read `config/` without explicit section-scoped consent).

**Docker provider via socket proxy.** Traefik (`traefik:v3.8.2`, digest-pinned) uses `--providers.docker=true`,
`exposedByDefault=false`, `endpoint=unix:///socket/docker.sock`, `network=traefik`. The socket is exposed through
`dockerproxy-traefik` (`wollomatic/socket-proxy`, read-only, non-root `65534:$DOCKER_GID`, `cap_drop: ALL`,
`no-new-privileges`, tmpfs), allowing only `GET` `version|info|containers/json.*|events.*|containers/{id}/json.*`
and `HEAD /_ping` (`containers/{id}/json` is required by the provider, accepted exposure AR-13; Dozzle and logtfy
use separate proxies with their own allowlists — Dozzle is logs/stats-only, while logtfy's proxy permits container
inspect `containers/{id}/json` plus logs, matching AR-13). Containers set `traefik.enable=true`; labels on `admin` set
`traefik.docker.network=vps0_admin`. The `traefik` network (`172.19.0.0/24`) pins Traefik at **`172.19.0.7`**
because host tunnel SNAT/FORWARD rules allow only that source. `vps0_admin` carries Authelia/CrowdSec/Web
UI/Dozzle/Uptime; `vps0_auth_db` (Redis) and app DB networks are internal.

**Entrypoints, file config, routers.** `web :80`, `websecure :443` (published);
`--entryPoints.websecure.http.middlewares=hsts@file`. Inline file config (`configs.traefik_dynamic`) defines the
file middlewares plus:

- `http-to-public-exposure`: rule `Host(home.${BASE_SERVICES_DOMAIN}) || Host(*.home.${BASE_SERVICES_DOMAIN})`,
  entrypoint `web`, priority **100**, service → `http://10.99.0.2:80`.
- `https-to-public-exposure`: TCP rule `HostSNI(home.${BASE_SERVICES_DOMAIN}) ||
  HostSNI(*.home.${BASE_SERVICES_DOMAIN})`, entrypoint `websecure`, `tls.passthrough: true`, service →
  `10.99.0.2:8443`, serversTransport `public-exposure-proxy` with `proxyProtocol: {version: 2}`. No vps0
  cert/middleware sees `home.*`.
- Catch-all redirect (Docker labels): `catchall-redirect`, rule `HostRegexp` matching any host, entrypoint `web`, priority **1**,
  middleware `redirect-to-https` (`scheme=https`, `permanent=true`). Priority 100 for `home.*` beats it, so srv0's
  redirect and HTTP-01 pass.
- **ACME:** resolver `le` (`email=$DOMAIN_OWNER_EMAIL`, `storage=/acme/acme.json`) with `tlsChallenge=true`
  (TLS-ALPN-01). No port-80 `/.well-known/acme-challenge/` interceptor; port 80 has only the catch-all redirect and
  `home.*` passthrough.

**Public app routers via Compose labels.** Each app sets `traefik.enable=true`, `Host(...)`,
`entrypoints=websecure`, `tls=true`, `tls.certresolver=le`, middlewares, and a service port label. Examples:
`docker.<CLOUD_SERVICES_DOMAIN>` (Dozzle, `crowdsec-bouncer,authelia,geoblock`); `send.<CLOUD_SERVICES_DOMAIN>`
with priority-100 `send` (full stack) and priority-200 `send-public` (crowdsec+geoblock) for public download paths
(AR-21); `times.<CLOUD_SERVICES_DOMAIN>` with `our-times` and priority-100 `our-times-static` PWA assets;
`ytdl.<CLOUD_SERVICES_DOMAIN>` (metube, crowdsec+authelia); `ln.<BASE_SERVICES_DOMAIN>` (Shlink, crowdsec);
`ikom.<BASE_SERVICES_DOMAIN>` regex redirect to `ikom.<CLOUD_SERVICES_DOMAIN>`; `traefik.<CLOUD_SERVICES_DOMAIN>`
dashboard (`api@internal`, full stack). `compose.private.yaml` (gitignored) adds a private pair in the same shape.
Repo note: `plausible.<BASE_SERVICES_DOMAIN>` sets `tls=true` without `tls.certresolver=le`; all other vps0 app
routers set it.

**vps0 file middlewares:**

- `hsts@file` (entrypoint default on `websecure`): `stsSeconds: 15552000` (180 days), `stsIncludeSubdomains:
  false`, `stsPreload: false`.
- `crowdsec-bouncer@file`: plugin v1.8.4, `crowdsecMode: stream`, LAPI `http://crowdsec:8080` (key
  `CROWDSEC_BOUNCER_KEY`), AppSec `http://crowdsec:7422`. The CrowdSec plugin's `forwardedheaderstrustedips` has
  `127.0.0.1/32` plus a Cloudflare CIDR list (so the plugin trusts forwarded headers from those ranges). Traefik
  core has no `forwardedHeaders.trustedIPs` configured and ignores incoming XFF by default; `compose.yaml` says no
  vps0 host is Cloudflare-proxied (DNS-only). If a host is ever proxied, review both the plugin list and Traefik's
  own forwarded-header trust, and firewall the origin to Cloudflare only.
- `geoblock@file`: plugin `geoblock` v0.3.9, allowlist mode (`blackListMode: false`), `allowUnknownCountries:
  false`, API `https://get.geojs.io/v1/ip/country/{ip}`, `allowLocalRequests: true`; countries committed in
  `compose.yaml` (`CA, TZ, US, GB`).
- `authelia@file`: `forwardAuth` to `http://authelia:9091/api/verify?rd=https://auth.<CLOUD_SERVICES_DOMAIN>/`,
  `maxResponseBodySize: 1048576`, `trustForwardHeader: true`, `authResponseHeaders` = `Remote-User, Remote-Groups,
  Remote-Name, Remote-Email`.

Traefik writes JSON access logs to `/var/log/traefik/access.log`; `traefik-logrotate` rotates at 100 MiB, keeps 10
compressed copies (`copytruncate`); CrowdSec tails this file. No auth/CrowdSec/Web UI port is published to the
host; those containers share the ordinary `vps0_admin`/`traefik` bridges (not `internal: true`), while app database
networks such as `vps0_auth_db` are internal.

## 4. srv0 Traefik — the private origin

**Self-managed HelmChart, not the K3s addon.** `scripts/k3s-server-config-common.yaml` has `disable: [traefik]`.
`targets/srv0/k3s-base/templates/traefik.yaml` is a pinned `helm.cattle.io/v1` HelmChart CR (namespace `base`,
`targetNamespace: edge`, `createNamespace: false`, `failurePolicy: abort`, `forceConflicts: true`) for chart
`traefik` (`https://traefik.github.io/charts`, version **42.2.0**, image
`rancher/mirrored-library-traefik:3.7.16`). The chart's `crds/` installs CRDs on first install; Helm does not
upgrade them, so before a chart bump run `bash scripts/apply-traefik-crds.sh` (renders the exact pinned chart,
extracts CRDs, applies server-side with `--force-conflicts`). No CRD copy is kept. `namespace-ingress-policies.yaml` gives `edge`
PSA `privileged` (hostPorts); `base`/`apps` enforce `baseline`.

- **DaemonSet:** `nodeSelector: infra.local/external-exposed: "true"`, `priorityClassName:
  system-cluster-critical`, rolling update `maxUnavailable: 1`, `maxSurge: 0` (old pod releases hostPorts first),
  `service.enabled: false` (no ServiceLB/NodePort/LB VIP; CNI hostPort DNAT is the only way in and preserves client
  sources except pod/loopback hairpin). Resource tier `large`; Prometheus scrape port `8082`; plugin `emptyDir` at
  `/plugins-storage`.
- **Namespaced RBAC/providers:** `rbac.namespaced: true` → one Role/RoleBinding in `edge`, **no ClusterRole**
  (AR-6/AR-16). CRD and Ingress providers watch only `namespaces: [edge]`; CRD provider sets
  `allowExternalNameServices: true`; Ingress sets `publishedService.enabled: false`; Gateway provider/API disabled.
  AR-16 records that the providers still read Secrets in `edge` (only `edge-tls`, temporary cert-manager material,
  Traefik release metadata).
- **Entrypoints/hostPorts:** `web :80` (redirect to `websecure`, scheme `https`, `permanent=true`, **priority
  10**), `websecure :443`, `websecure-proxy :8443`. Both secure listeners set `respondingTimeouts.readTimeout=0`
  (no read timeout for long streams) and default middleware `edge-hsts@kubernetescrd`; `websecure-proxy` sets
  `proxyProtocol.trustedIPs=10.99.0.1/32`. Other args: dashboard API on, anonymous usage off, INFO logs, JSON
  access-log format, `--experimental.abortonpluginfailure=true` (plugin failure aborts rather than running without
  security plugins), plugins geoblock `v0.3.9` / `crowdsec-bouncer-traefik-plugin` `v1.8.4`.
- **HSTS middleware name:** `edge-middlewares.yaml` defines Middleware `hsts` in namespace `edge`. Traefik's CRD
  provider refers to it as `edge-hsts@kubernetescrd` (`<namespace>-<name>@kubernetescrd`), which is exactly what
  `traefik.yaml` references on the secure entrypoints. `nextcloud-hsts` is separate.
- **PROXY trust:** `:8443` reads PROXY v2 only when the TCP peer is `10.99.0.1/32` (hub SNAT). vps0's
  `public-exposure-proxy` serversTransport prepends the browser's real IP/port; wrong trust means srv0
  ignores/misparses the header, breaking geoblock, CrowdSec, Authelia, `private-access`, logs, rates.

**`edge-tls` — one exact-SAN certificate for both secure listeners.**
`targets/srv0/k3s-edge/templates/edge-certs.yaml` generates a cert-manager `Certificate` `edge-tls` in `edge`:
`secretName: edge-tls`, `issuerRef: {name: letsencrypt-prod, kind: ClusterIssuer}`, one exact `dnsNames` entry
`<each EDGE_ROUTES key>.<SERVICES_DOMAIN>`. Adding/removing a route key re-issues it on the next `srv0-edge`
deploy. Every IngressRoute sets `tls.secretName: edge-tls`; both secure listeners serve the same cert, private
hostnames are in the SAN list too, and route placement/`private-access` is the gate. **No wildcards or per-app
certs.**

cert-manager (chart 1.21.3) in `cert-manager.yaml` defines `letsencrypt-prod` (and `letsencrypt-staging`)
ClusterIssuers using ACME **HTTP-01** with solver Ingress class `traefik` and annotations `router.entrypoints:
web`, `router.tls: "false"`, `router.priority: "42"` (beats the web→websecure redirect's priority 10). The solver
pod runs in `edge`; `allow-acme-solver` selects `acme.cert-manager.io/http01-solver: "true"` and allows ingress
from `edge`/Traefik on TCP **8089**. Challenge path: Let's Encrypt →
`http://<host>.<SERVICES_DOMAIN>/.well-known/acme-challenge/...` → vps0:80 `http-to-public-exposure` (priority 100)
→ tunnel → srv0:80 → solver Ingress (priority 42) → solver pod:8089. srv0 also has self-signed `k3s-local-ca`/
`ca-issuer` and the staging issuer; `edge-tls` uses `letsencrypt-prod`.

## 5. The `EDGE_ROUTES` model (`targets/srv0/k3s-edge/`)

`targets/srv0/k3s-edge/values.yaml` is the **only srv0 hostname inventory**. Machine-specific values
(`SERVICES_DOMAIN`, `LAN_CIDR`, `GEOBLOCK_CONFIG_SUBSET`, `CROWDSEC_BOUNCER_KEY`) come from
`config/srv0/values.yaml` as a later `-f`; `srv0-edge` has no dependencies. Each key is a hostname label: host =
`<key>.<SERVICES_DOMAIN>`:

```yaml
EDGE_ROUTES:
  tv:
    exposure: public
    service: {name: jellyfin, namespace: apps, port: 8096}
    middlewares: [crowdsec-bouncer, jellyfin-ratelimit]
    bootstrapPrivate: true
```

**Generated by `edge-routes.yaml`:**

1. **ExternalName Services:** every unique `(namespace, name)` referenced by a route/rule `service` gets Service
   `<namespace>-<name>` in `edge`, type `ExternalName`, `externalName: <name>.<namespace>.svc.cluster.local`, port
   `http` with the given port.
2. **IngressRoutes** (one per host, plus `<host>-edge-proxy` only when bootstrap mode splits `proxy: true` rules):
   entrypoints `websecure` always, `websecure-proxy` if `exposure: public` and not in bootstrap mode, `web` if
   optional `route.http` (unused). Rules match `Host(<key>.<SERVICES_DOMAIN>)` AND `PathPrefix(<path>)` (default `pathType`/path
   `/`) or `Path(<path>)` for `pathType: Exact`; no `rules` → one implicit `/` rule. Rule `middlewares`
   **replace** route `middlewares` when the key is present (even `[]`), so path rules must repeat protection they
   want. Rule `service` overrides route `service`; `internal: api@internal` targets Traefik's API as a
   `TraefikService`. Every IngressRoute sets `tls.secretName: edge-tls`.
3. **`private-access` injection:** if `exposure: private` or rule `private: true`, prepend `private-access` to that
   rule's list unless present.
4. **Path specificity:** `opodsync` uses exact `Path` `/register.php`; `data` uses longer paths such as
   `/flow/tasks/api/upload` over `/flow`, winning by default rule-length priority. The only explicit srv0
   priorities are the web redirect `10` and ACME solver Ingress `42`.

**Exposure/private/bootstrap.**

- `exposure: public`: on `websecure` and `websecure-proxy`; source IP on `websecure-proxy` comes from PROXY
  protocol (real browser).
- `exposure: private`: `websecure` only; every rule gets `private-access` (`<LAN_CIDR>` + `10.100.0.0/24`). A
  public request through vps0 passthrough lands on `:8443` where the host has no IngressRoute (typically 404 after
  TLS); `private-access` is the second gate (misattached route → 403 outside ranges).
- `private: true` on a rule of a public host (e.g. `data` `/api/notify`, `middlewares: []`): host route is on both
  listeners, but that rule gets `private-access` prepended; public callers get 403 based on their real
  PROXY-protocol IP, LAN/VPN callers pass.
- `bootstrapPrivate` / `BOOTSTRAP_PRIVATE_APPS` / `proxy: true`: comments describe a first-boot mode where
  routes stay on the LAN/VPN listener until Authelia is Ready. **Current template:** `edge-routes.yaml` never reads
  `route.bootstrapPrivate`, so per-route `bootstrapPrivate` flags are currently inert. `proxy: true` is also inert
  while the global switch is `"false"`: `$proxyRules` is only populated when `BOOTSTRAP_PRIVATE_APPS` is `"true"`,
  so no `<host>-edge-proxy` IngressRoute is rendered and every public host is on both secure listeners normally.
  When the switch is `"true"`, *every* public host's main IngressRoute drops `websecure-proxy` and exists only on
  `websecure`; rules with `proxy: true` split into `<host>-edge-proxy` on both `websecure` and `websecure-proxy`
  (today only `opodsync` `/register.php`). Treat the switch as a global emergency knob; leave it `"false"`
  normally.

**Adding/changing/removing a route:** deploy the workload + Service in `base`/`apps`/`apps-privileged` (or add a
vps0 Compose app + labels); add one `EDGE_ROUTES.<label>` entry with `exposure`, `service`, `middlewares` (and
`rules` for path-specific backends/middlewares, `private: true` for a private path); choose auth (forward-auth,
OIDC/app-native, or `exposure: private`) and put deployment-specific Authelia rules in `config/`, never charts; run
`bash scripts/validate.sh srv0` (and `vps0` if touched); deploy in order `srv0-base` (if base/values changed),
`srv0-apps` (for the workload), then `srv0-edge` (see [Operations: deploy](../reference/operations.md#deploy)).
The next `srv0-edge` deploy re-renders `edge-tls` SANs and cert-manager reissues via HTTP-01; removing a key
removes SAN, IngressRoute, and unreferenced ExternalName Services. Service/port/middleware-only changes update the
IngressRoute without changing cert names.

## 6. Middlewares and security layers

### srv0 Middleware CRs (namespace `edge`)

| Name | File | Purpose / settings |
|---|---|---|
| `geoblock` | `edge-middlewares.yaml` | `geoblock` v0.3.9; allowlist via `https://get.geojs.io/v1/ip/country/{ip}` (the template comment's self-hosted MaxMind note is stale); `allowLocalRequests: true`, `allowUnknownCountries: false`, `blackListMode: false` + `GEOBLOCK_CONFIG_SUBSET` from `config/srv0/values.yaml`; monthly update |
| `crowdsec-bouncer` | `edge-middlewares.yaml` | plugin v1.8.4; `crowdsecMode: stream`; LAPI `https://crowdsec-service.<platform>.svc.cluster.local:8080`, `crowdsecLapiTLSInsecureVerify: "true"` deliberate, key from values; AppSec `http://crowdsec-appsec-service.<platform>.svc.cluster.local:7422/`; trusted forwarded IP `127.0.0.1/32` |
| `crowdsec-bouncer-no-appsec` | `edge-middlewares.yaml` | same plugin, `crowdsecappsecenabled: false`; only D4TA FL0W upload path |
| `forwardauth-authelia` | `edge-middlewares.yaml` | `forwardAuth` `http://authelia.base.svc.cluster.local/api/authz/forward-auth`, `trustForwardHeader: true`, copies `Remote-User`, `Remote-Groups`, `Remote-Email`, `Remote-Name` |
| `private-access` | `edge-middlewares.yaml` | `ipAllowList` `<LAN_CIDR>` + `10.100.0.0/24`; auto-prepended private routes/rules |
| `local-no-store` / `hsts` | `edge-middlewares.yaml` | `Cache-Control: no-store` on HA `/local/community`; HSTS `stsSeconds: 15552000`, includeSubdomains/preload false; referenced by entrypoints as `edge-hsts@kubernetescrd` (`edge` namespace + `hsts`) |
| `auth-ratelimit` / `ntfy-ratelimit` / `admin-ratelimit` / `jellyfin-ratelimit` | `rate-limits.yaml` | per-IP: 20/s burst 60 (Authelia `/api` only, `/static` exempt); 20/s 50; 20/s 50; 25/s 50 |
| `nextcloud-hsts` | `rate-limits.yaml` | `stsSeconds: 15552000` on Nextcloud rules |

vps0 file middlewares (`hsts`, `authelia`, `geoblock`, `crowdsec-bouncer`, `@file`) plus Docker-label middlewares
`redirect-to-https`, `ikom-redirect-rewrite`, private-overlay redirect. Rate limits use the forwarded client IP
(PROXY-protocol-recovered on 8443 from the trusted hub).

### Composition per route (`EDGE_ROUTES` examples)

- `tv` (Jellyfin): `[crowdsec-bouncer, jellyfin-ratelimit]`; no geoblock or forward-auth; app-native auth;
  `bootstrapPrivate: true`.
- `immich` / `music` / `links`: `[crowdsec-bouncer, geoblock]`; native/OIDC app auth, no forward-auth; all
  `bootstrapPrivate: true`.
- `nextcloud`: `/heartbeat` → `[nextcloud-hsts]`, `/` → `[nextcloud-hsts, geoblock, crowdsec-bouncer]`; Authelia
  OIDC via `user_oidc`, no forward-auth middleware.
- `ha`: `exposure: private`; `/local/community` → `[geoblock, local-no-store]`, `/` → `[geoblock,
  crowdsec-bouncer]`; prepends `private-access`.
- `files` (FileBrowser): `exposure: private`, no listed middlewares → only `private-access`; OIDC-only app auth
  (password disabled).
- `data` (D4TA): default `[geoblock, crowdsec-bouncer, forwardauth-authelia]`; `/dscpln/api` → `[geoblock,
  crowdsec-bouncer]`; `/flow/tasks/api/upload` → `[geoblock, crowdsec-bouncer-no-appsec, forwardauth-authelia]`;
  `/flow` → `[geoblock, crowdsec-bouncer, forwardauth-authelia]`; `/api/notify` → `private: true`, `[]` (only
  `private-access`); `/tags`, `/lockdown` carry crowdsec+forward-auth without geoblock; `/dscpln`, `/watxt` full
  stack. Rule middlewares replace route defaults.
- `opodsync`: default `[crowdsec-bouncer, geoblock]`; exact `/register.php` → `[forwardauth-authelia]` with `proxy:
  true`; Authelia requires two-factor only there, bypasses rest.
- `grafana`: `[admin-ratelimit, crowdsec-bouncer, forwardauth-authelia, geoblock]` **and** Grafana is an OIDC-only
  Authelia client. `k8s` (Headlamp) has `forwardauth-authelia`; comments say it is the sole identity gate and the
  backend uses a read-only ServiceAccount (OIDC config present for later).
- `auth` (Authelia portal): `/static` → `[crowdsec-bouncer]`, `/api` → `[crowdsec-bouncer, auth-ratelimit]`, `/` →
  `[crowdsec-bouncer]`; bypass rule for `auth.<SERVICES_DOMAIN>`.
- `traefik` (dashboard): `internal: api@internal`, `[geoblock, crowdsec-bouncer, forwardauth-authelia,
  admin-ratelimit]`.
- Geoblock is not universal: absent on `tv`, `auth`, private `files`, `data` `/tags`, `/lockdown`, private
  `/api/notify`, and exact overrides Nextcloud `/heartbeat`, opodsync `/register.php` (on `/register.php` only
  `forwardauth-authelia` remains, so CrowdSec is absent there too). Order is explicit and not uniform:
  `admin-ratelimit` is first on `crowdsec` and `grafana`, but on `traefik` it runs after geoblock, CrowdSec, and
  Authelia. `private-access` runs first on private rules.

## 7. Authentication in depth

### Three auth styles

1. **Authelia forward-auth.** Route lists `forwardauth-authelia` (srv0) or `authelia@file` (vps0). Traefik sends
   request metadata + session cookie to Authelia (`/api/authz/forward-auth` on srv0, `/api/verify` on vps0). Valid
   session + allowed rule → 200 with identity headers (`Remote-User`, `Remote-Groups`, `Remote-Name`,
   `Remote-Email`) copied to the app; otherwise redirect to the portal (or 401/403) and the app is never called.
   `trustForwardHeader: true` on both edges; `docs/reference/security.md` records forged `X-Forwarded-Host`,
   `X-Forwarded-Uri`, `X-Original-URL` did not bypass auth.
2. **Authelia OIDC.** App redirects to `https://auth.<SERVICES_DOMAIN>/api/oidc/authorization`; Authelia logs the
   user in per policy and returns a code to the app's exact redirect URI; app backend exchanges at
   `/api/oidc/token` (secret + PKCE where configured), reads `/api/oidc/userinfo`, and creates its own session.
   srv0 OIDC clients (`k3s-base/templates/authelia.yaml`): `immich`, `open-webui`, `headlamp`, `linkwarden`,
   `grafana`, `filebrowser`, `nextcloud`; mostly `two_factor`, `linkwarden` `one_factor`, several require PKCE.
   srv0 cookie scoped to `auth.<SERVICES_DOMAIN>` (domain `<SERVICES_DOMAIN>`). vps0 Authelia has no OIDC provider
   block.
3. **App-native auth / no Authelia.** Routes without forward-auth rely on app auth or are intentionally public.
   AR-14 lists public apps without Authelia forward-auth: `immich`, `nextcloud`, `jellyfin` (`tv`), `navidrome`
   (`music`), `linkwarden` (`links`), `seerr`, `ntfy`, `open-webui` (`gpt`), `fmd`, `opodsync` (except
   `/register.php`); `rss` (FreshRSS) is also app-native. `ntfy` denies anonymous access and uses write-only
   publisher tokens; vps0 `send-public` links are intentionally public (AR-21) while the upload UI router is behind
   Authelia. Route map and chart values are authoritative.

### Basic Auth + Authelia conflict

Repo rule (`docs/reference/security.md`): do **not** put Authelia forward-auth in front of an app using HTTP Basic Auth on
the same `Authorization` header. Authelia treats the app's Basic credential as its own login and rejects it or
redirects XHR calls to the portal — the app loads but API writes fail. Use an app-specific forward-auth sidecar or
app-native auth instead. OIDC routes normally avoid forward-auth too; Grafana is the notable route with both edge
forward-auth and OIDC.

### Authelia dual-source configuration

**srv0** (`k3s-base/templates/authelia.yaml`, chart `authelia` 0.11.23, image 4.39.28, namespace `base`):

- Structural rules (in order, first match wins, `default_policy: deny`): (1) `*.<SERVICES_DOMAIN>` resource
  `^/\.well-known/acme-challenge/.*$` → `bypass`; (2) bypass for `tv`, `ha`, `music`, `immich`, `links`, `auth`;
  (3) `opodsync` `^/register\.php$` → `two_factor`, then `opodsync` → `bypass`; (4) `grafana` `^/api/health$` →
  `bypass`; (5) deployment rules from `AUTHELIA_ACCESS_CONTROL_RULES` in `config/srv0/values.yaml` (Helm templating
  allowed; inserted before catch-all); (6) catch-all `*.<SERVICES_DOMAIN>` → `two_factor` for `group:admins`.
- Users from `AUTHELIA_USERS_DATABASE` in `config/srv0/values.yaml` → Secret `authelia-users` mounted at
  `/config/users/users-database.yaml`; `_HASHED` OIDC secrets → Secret `authelia-oidc-secrets` at `/secrets/oidc`.
  Postgres + Redis deploy in the same template with `nfs-apps` PVCs (`authelia-db-pvc`, `authelia-session-pvc`).
  Secret inputs are hashed into a pod annotation so Secret-only changes roll the pod.
- Sessions 12 h inactivity / 7 days expiry (synced with vps0); regulation 3 retries / 120 s / 1 h ban; TOTP issuer
  `<SERVICES_DOMAIN>`; log level debug for logtfy login notifications. `allow-authelia-internal` plus base
  `allow-traefik-ingress` control access.

**vps0** (`targets/vps0/compose/files/authelia/configuration.base.yml`, Compose service `authelia`):

- Base rules: `default_policy: deny`, `auth.<CLOUD_SERVICES_DOMAIN>` bypass, sale-domain rules (only `/admin` and
  `/api/admin` require `one_factor`, rest bypass), catch-all `*.<CLOUD_SERVICES_DOMAIN>` `two_factor` for
  `group:admins`, marker `# __AUTHELIA_ACCESS_RULES__`.
- `scripts/render-vps0-authelia.sh` (run on vps0) inserts `config/vps0/authelia/access_control.yml` at the marker,
  substitutes `CLOUD_SERVICES_DOMAIN` and the four Authelia secrets from `config/vps0/compose.env`, and writes
  `${COMPOSE_STATE_DIR}/authelia/config/configuration.yml` mode 0600; `--check` fails if missing/stale. Run before
  `docker compose up`. First match wins; base bypass rules above the marker take precedence.
- Users from read-only mount `config/vps0/authelia/users_database.yml` → `/config/users_database.yml` (template in
  `targets/vps0/config_template/authelia/`). SQLite `/config/db.sqlite3`, sessions in `authelia-db` Redis on
  internal `vps0_auth_db`, notifier `/config/notification.txt`. The `auth.<CLOUD_SERVICES_DOMAIN>` router itself
  lists `crowdsec-bouncer,authelia,geoblock`; its bypass lets the self-applied forward-auth check pass without
  looping.

The deployments are **independent**: separate users/Secrets, DBs (SQLite vs Postgres), Redis, cookie domains
(`auth.<CLOUD_SERVICES_DOMAIN>` vs `auth.<SERVICES_DOMAIN>`), rule sets; a login on one edge gives no session on
the other. Shared defaults are synced manually. Personal group names must not appear in charts (hard rule);
deployment rules belong in `config/`.

### NetworkPolicy edge boundary

Full model: [Platform: NetworkPolicy model](../reference/platform.md#networkpolicy-model), [Security](../reference/security.md). Traefik
boundary:

- `edge`: `deny-all-ingress` + `allow-traefik-ingress` selecting `app.kubernetes.io/name: traefik`. Allows pods
  from any namespace on TCP 80/443/8000/8443; hub `10.99.0.1/32` on 80 and **8443** only; VPN `10.100.0.0/24` on
  80/443 only; LAN `<LAN_CIDR>` on 80/443 only. `8443` is excluded for LAN/VPN (public-exposure listener expecting
  PROXY protocol from the hub). `allow-acme-solver` allows edge/Traefik → solver pod on 8089.
- App namespaces (`base`, `apps`, `platform`, `apps-privileged`): `deny-all-ingress` + `allow-traefik-ingress` from
  `edge` Traefik pods; per-app policies narrow the rest.
- Host side: `scripts/k3s-node-prep.sh` opens Traefik 80/443 and K3s/VPN ports and trusts pod/service/VPN CIDRs;
  tunnel client-entrypoint raw INPUT/FORWARD accepts handle `pubexp-client0`; NetworkPolicies still gate the pod
  after hostPort DNAT. vps0 publishes Traefik 80/443 only; auth/CrowdSec/Web UI ports are not published to the
  host (they communicate over the non-internal `vps0_admin`/`traefik` bridges; app DB networks are `internal`).

## 8. CrowdSec and other edge controls

### CrowdSec vps0 vs srv0

| Aspect | vps0 | srv0 |
|---|---|---|
| Packaging | One container `crowdsecurity/crowdsec:v1.8.3`: LAPI + agent + AppSec; collections `linux,traefik,appsec-virtual-patching,appsec-generic-rules` | HelmChart `crowdsec` 0.24.3 (app v1.8.3) in `platform`: separate LAPI Deployment, agent DaemonSet (all nodes), AppSec Deployment, plus separate `crowdsec-web-ui` |
| Logs/AppSec | `acquis.yaml`: `/var/log/traefik/access.log` (`type: traefik`) + AppSec listen `0.0.0.0:7422`, config `crowdsecurity/virtual-patching` | chart AppSec listen `0.0.0.0:7422`, path `/`, virtual-patching; agent acquisition edge pods `traefik-*`, program `traefik`, `poll_without_inotify: true` |
| LAPI/bouncer | HTTP `crowdsec:8080`, AppSec HTTP `crowdsec:7422`; key in Compose env | TLS LAPI via `crowdsec-root-ca-issuer`; bouncer `https://crowdsec-service.<platform>.svc.cluster.local:8080` with `crowdsecLapiTLSInsecureVerify: "true"` deliberate; AppSec HTTP `crowdsec-appsec-service...:7422`; key in values/Secret/Middleware CR |
| UI | `crowdsec_web_ui` on `crowdsec.<CLOUD_SERVICES_DOMAIN>` behind full stack; machine password in Compose env | `crowdsec-web-ui` on `crowdsec.<SERVICES_DOMAIN>` behind `admin-ratelimit,crowdsec-bouncer,forwardauth-authelia,geoblock`; password from `crowdsec-secrets`, mounts `crowdsec-root-ca`, scrapes LAPI/agent/AppSec metrics |
| Whitelists | `internal.yaml` whitelists `^172[.]19[.]0[.]` (internal Docker monitors); SPA whitelists plausible/crowdsec-webui/send API GET bursts | `crowdsec-lapi-configs` Secret mounts 7 whitelists into agent+LAPI: navidrome, immich, homeassistant webhooks, seerr, linkwarden, fmd stale-key 401/403 POST, crowdsec-webui |
| Notifications | HTTP POST JSON to `https://ntfy.home.<BASE_SERVICES_DOMAIN>/<TARGET>_services_crowdsec` | HTTP POST to `http://ntfy.base.svc.cluster.local:3000/<TARGET>_services_crowdsec`; `allow-crowdsec-ntfy-egress` permits LAPI→ntfy:3000 |
| Profile | IP remediation → `ban` **672h (28 days)** + notify | same inline profile (672h ban + notify) |

The 672-hour default is why AR-3 notes the home WAN IP is not allowlisted and a `/.env`-style probe from home can
self-ban the public edge for 28 days.

**Bouncer and AppSec upload exception.** `crowdsecMode: stream` keeps the bouncer synced with LAPI decisions via
the stream API (authenticated by the bouncer key) instead of querying LAPI per request; AppSec adds a synchronous
request check. srv0 sets `--experimental.abortonpluginfailure=true`; vps0 does not. AppSec parses JSON bodies into
WAF arguments; since CrowdSec v1.8.3 (Coraza 3.8), bodies over `SecArgumentsLimit` (default 1000) are dropped as
`too_many_args`; the bouncer sends up to 10 MiB of each body (`docs/reference/security.md`). D4TA FL0W's raw multi-MB export
upload at `/flow/tasks/api/upload` therefore gets `crowdsec-bouncer-no-appsec` (IP/LAPI decisions still active,
plus geoblock + Authelia), path-scoped only; longer path beats `/flow`. Use a similarly path-scoped rule for any
other body-heavy upload, never a host-wide exclusion.

**CrowdSec PKI/rotation (srv0).** `crowdsec-pki.yaml` creates self-signed `ClusterIssuer
crowdsec-root-ca-selfsigned`, 10-year CA `Certificate crowdsec-root-ca` (`isCA: true`, `commonName: crowdsec-ca`,
secret `crowdsec-root-ca`, ECDSA P-256, `duration: 87600h`, `renewBefore: 8760h`), and namespaced `Issuer
crowdsec-root-ca-issuer`. The chart's bundled 90-day CA renewed at the same instant as all leaves and stranded
LAPI/agents (2026-11-21), so leaves rotate under the long-lived CA. Pods read TLS files at startup;
`crowdsec-cert-roll.yaml` (CronJob `23 * * * *`, `concurrencyPolicy: Forbid`) hashes the five Secrets
(`crowdsec-root-ca`, `crowdsec-lapi-tls`, `crowdsec-agent-tls`, `crowdsec-appsec-client-tls`,
`crowdsec-appsec-server-tls`) and patches annotation `checksum/crowdsec-pki` onto `deployment/crowdsec-lapi`,
`deployment/crowdsec-appsec`, `deployment/crowdsec-web-ui`, `daemonset/crowdsec-agent` so the stack rolls together.
Its Role only `get`s those five Secrets and `get`/`patch`es those three named Deployments and one DaemonSet.

### Geoblock, rate limits, HSTS/headers

- Both edges run `geoblock` v0.3.9 allowlist (`blackListMode: false`), rejecting unknown countries,
  `allowLocalRequests: true`, API `https://get.geojs.io/v1/ip/country/{ip}` (only the srv0
  `edge-middlewares.yaml` has the stale "self-hosted MaxMind" comment). vps0 countries are committed in
  `compose.yaml`; srv0 expects `GEOBLOCK_CONFIG_SUBSET` in `config/srv0/values.yaml` inserted at 6-space indentation
  under `spec.plugin.geoblock` (wrong indentation breaks render). Geoblock is per-route (section 6); order is
  explicit and not consistently early — vps0 routers commonly put geoblock last
  (`crowdsec-bouncer,authelia,geoblock`), and srv0 `crowdsec`/`grafana` put it after CrowdSec+Authelia, while some
  srv0 routes (e.g. `data` default) put it first. Check the specific route's middleware list.
- Rate limits (srv0 per-IP): `auth-ratelimit` 20/s burst 60 on Authelia `/api` only (`/static` exempt so SPA chunk
  bursts don't blank the login page); `ntfy-ratelimit` 20/s 50; `admin-ratelimit` 20/s 50 (CrowdSec UI/Grafana/
  Traefik dashboard); `jellyfin-ratelimit` 25/s 50.
- HSTS: vps0 entrypoint `hsts@file` (`stsSeconds: 15552000`, no includeSubdomains/preload); srv0's `hsts`
  Middleware has the same values and is referenced by both secure entrypoints as `edge-hsts@kubernetescrd`;
  `nextcloud-hsts` also uses `stsSeconds: 15552000`.
  `local-no-store` sets `Cache-Control: no-store` on HA `/local/community`. No other custom security-header
  middleware is defined in `k3s-edge`.
- **Falco** (eBPF syscall sensor in `platform`) and **OpenCanary** (honeypot in `apps-privileged`) are separate
  detection systems, not part of the Traefik/Authelia/CrowdSec edge; see
  [Operations: detection](../reference/operations.md#detection) and [Security](../reference/security.md).

## 9. End-to-end walkthroughs

### A. Public app on vps0: `https://docker.<CLOUD_SERVICES_DOMAIN>/`

1. DNS-only → vps0 public IP; Docker publishes 443 to Traefik. Docker router `dozzle` (`Host` + `websecure` +
   `tls.certresolver=le`) terminates TLS with the per-host cert issued via ACME TLS-ALPN-01.
2. `websecure` entrypoint runs `hsts@file`; router middlewares (label order) are
   `crowdsec-bouncer@file,authelia@file,geoblock@file`.
3. CrowdSec plugin checks the client IP against streamed LAPI decisions and sends the request to AppSec at
   `crowdsec:7422`; ban/WAF match is rejected.
4. Authelia forward-auth is called at `authelia:9091/api/verify?rd=https://auth.<CLOUD_SERVICES_DOMAIN>/`; without
   a session it redirects to the portal (login + TOTP; portal itself runs full stack but bypasses its own domain
   rule); with a session it returns 200 and identity headers are copied.
5. Geoblock checks the country allowlist.
6. Traefik proxies over `vps0_admin` to Dozzle:8080 (narrow socket-proxy rules); HSTS header is on the response.
7. Failure variants: TLS warning → missing cert/resolver; early reject → CrowdSec/geoblock; login loop → Authelia
   rules/stale rendered config/cookie domain mismatch.

### B. Public srv0 app under `home.*`: `https://tv.<SERVICES_DOMAIN>/`

1. DNS → vps0; SNI `tv.<SERVICES_DOMAIN>` matches vps0 TCP router `HostSNI(home.<BASE_SERVICES_DOMAIN>) ||
   HostSNI(*.<home>.<BASE_SERVICES_DOMAIN>)` on `websecure`; `tls.passthrough: true` — no vps0 decrypt, cert, or middleware.
2. vps0 forwards raw TLS to `10.99.0.2:8443` via `public-exposure-proxy` (PROXY v2 with browser real IP/port).
   Packet leaves Traefik (`172.19.0.7`), SNATs to `10.99.0.1`, crosses the tunnel to srv0 (NAT/firewall/MSS
   internals in [Public-exposure tunnel](public-exposure-tunnel.md)).
3. srv0 hostPort 8443 DNATs to the edge Traefik pod; `allow-traefik-ingress` permits hub `10.99.0.1` on 8443;
   `websecure-proxy` trusts PROXY v2 from `10.99.0.1/32` and recovers the browser's real IP before middleware/logs.
4. Traefik terminates TLS with srv0's exact-SAN `edge-tls` cert (TLS ends at srv0, not vps0).
5. Matched `tv` IngressRoute (`websecure` + `websecure-proxy`) runs `[crowdsec-bouncer, jellyfin-ratelimit]` (no
   forward-auth/geoblock); LAPI/AppSec/rate limits use the recovered IP.
6. Traefik forwards to ExternalName Service `apps-jellyfin` → `jellyfin.apps.svc.cluster.local:8096`; `apps`
   `allow-traefik-ingress` allows the edge pod; Jellyfin handles its own login; response retraces path.

### C. Private srv0 route from LAN, VPN, public attacker (`files.<SERVICES_DOMAIN>`)

`files` is `exposure: private` (FileBrowser, OIDC-only).

- **LAN:** client connects to srv0 hostPort `443` (host firewall + edge policy allow `<LAN_CIDR>` on 80/443 only);
  hostPort DNAT preserves LAN source. `files-edge` exists only on `websecure`, presents `edge-tls` (exact SAN
  includes private hosts), has generated `[private-access]`; `<LAN_CIDR>` passes. FileBrowser redirects to
  `https://auth.<SERVICES_DOMAIN>/api/oidc/authorization` (public-exposure route), then completes OIDC callback; no
  forward-auth.
- **VPN:** split-horizon DNS returns `10.100.0.1`; TCP to `10.100.0.1:443` arrives from `10.100.0.x` (VPN NAT
  `RETURN` keeps real source for cluster traffic; see [Remote-access VPN](remote-access-vpn.md));
  `allow-traefik-ingress` and `private-access` both include `10.100.0.0/24` on 443.
- **Public attacker:** public DNS → vps0; SNI matches `*.home` passthrough to srv0 `:8443`, but `files` has no
  route on `websecure-proxy` (private is `websecure` only) → typically 404 after TLS. Even if misattached to 8443,
  prepended `private-access` sees the real public IP (PROXY header from vps0) and returns 403. Direct LAN/VPN
  connection to srv0:8443 is blocked by edge NetworkPolicy (hub-only on 8443) and `websecure-proxy` does not trust
  its PROXY header. A path-private rule on a public host (`data` `/api/notify`) is on both listeners but gated by
  `private-access` → 403 to public sources.

### D. HTTP→HTTPS and ACME issuance

- **vps0 own host** `http://docker.<CLOUD_SERVICES_DOMAIN>/`: `web` has only `catchall-redirect`
  (`HostRegexp`, priority 1) → permanent redirect to HTTPS; cert from ACME TLS-ALPN-01 on :443; no port-80
  challenge handler.
- **srv0 host from internet** `http://tv.<SERVICES_DOMAIN>/...`: vps0's `http-to-public-exposure` (priority 100)
  beats priority-1 redirect and forwards plain HTTP to `10.99.0.2:80` through the tunnel (SNAT to `10.99.0.1`;
  FORWARD/Docker-bridge nuance in tunnel doc). On srv0, `web` redirects to HTTPS (priority 10) or, for
  cert-manager's solver Ingress (class `traefik`, entrypoint `web`, TLS false, **priority 42**), routes
  `/.well-known/acme-challenge/...` to solver pod:8089; `allow-acme-solver` permits edge/Traefik → 8089. Authelia's
  structural challenge-path bypass is also present.
- **Renewal visibility:** `edge-tls` status via Certificate/Order/Challenge in `edge`; Grafana
  `CertificateUnhealthy` alerts when not Ready or expiring within 21 days. vps0 certs live in `acme.json` in
  Traefik's state dir; `traefik.<CLOUD_SERVICES_DOMAIN>` dashboard (behind full stack) shows live
  routers/middlewares/certs.

## 10. Operations and troubleshooting

### Read-only inspection

**vps0 (Compose host):**

```bash
sudo docker logs traefik --tail=100
sudo docker logs authelia --tail=100
sudo docker logs crowdsec --tail=100
sudo docker exec crowdsec cscli decisions list
sudo docker exec crowdsec cscli metrics
bash scripts/render-vps0-authelia.sh --check
curl --noproxy '*' -skI https://docker.<CLOUD_SERVICES_DOMAIN>/
openssl s_client -connect <vps0-ip>:443 -servername docker.<CLOUD_SERVICES_DOMAIN> \
  </dev/null 2>/dev/null | openssl x509 -noout -subject -dates -ext subjectAltName
sudo iptables -t nat -S POSTROUTING | grep 172.19.0.7
sudo iptables -S FORWARD | grep 10.99.0.2
```

Rendered Authelia is `${COMPOSE_STATE_DIR}/authelia/config/configuration.yml` (mode 0600, default under
`~/infra_state/compose_live_state/`); never paste secrets.

**srv0 (unlock kubeconfig with `scripts/kubeconfig-unlock.sh`):**

```bash
kubectl -n edge get ingressroute,middleware,service,secret,certificate
kubectl -n edge get ingressroute -o yaml
kubectl -n edge describe certificate edge-tls
kubectl -n edge get challenges,orders,ingress
kubectl -n edge logs daemonset/traefik --tail=100
kubectl -n base get helmchart traefik -o yaml
kubectl -n base get deploy,pods | grep -E 'authelia|grafana'
kubectl -n platform get deploy,pods | grep crowdsec
kubectl -n platform logs deploy/crowdsec-lapi --tail=100
kubectl -n platform logs deploy/crowdsec-appsec --tail=100
kubectl -n platform logs daemonset/crowdsec-agent --tail=100
kubectl -n edge get networkpolicy allow-traefik-ingress allow-acme-solver -o yaml
kubectl auth can-i --list --as=system:serviceaccount:edge:traefik
kubectl auth can-i get secrets -n base --as=system:serviceaccount:edge:traefik
# public cert/SANs only; never print private key
kubectl -n edge get secret edge-tls -o jsonpath='{.data.tls\.crt}' \
  | base64 -d | openssl x509 -noout -subject -dates -ext subjectAltName
curl --noproxy '*' -skI https://tv.<SERVICES_DOMAIN>/
openssl s_client -connect <srv0-lan-ip>:443 -servername tv.<SERVICES_DOMAIN> \
  </dev/null 2>/dev/null | openssl x509 -noout -ext subjectAltName
```

Preflight/deploy: `bash scripts/validate.sh srv0` / `vps0`; `bash scripts/apply-traefik-crds.sh` before a Traefik
chart bump (and first install); wait for Helm controller/rollout and `Certificate edge-tls` after `srv0-edge`; run
`render-vps0-authelia.sh` and redeploy vps0 after Authelia changes. See [Operations: deploy](../reference/operations.md#deploy).

### Common failure modes

| Symptom | Likely cause / check |
|---|---|
| Redirect loop / repeated login redirects | Authelia rule order (first match wins, default deny), stale vps0 rendered config (`--check`), cookie/domain mismatch, missing auth-domain bypass (portal relies on it) |
| App loads but API writes/XHR fail or redirect to portal | Authelia forward-auth in front of HTTP Basic Auth on `Authorization` — use app-native auth or app-specific sidecar; also check OIDC redirect URI/client-secret |
| All clients look like `10.99.0.1`; geoblock/CrowdSec/rates wrong; private route 403 publicly | PROXY trust mismatch: check vps0 `public-exposure-proxy` `proxyProtocol.version: 2`, srv0 `trustedIPs=10.99.0.1/32`, tunnel SNAT source `10.99.0.1`; check Traefik logs for PROXY errors |
| New host 404 or wrong cert | `EDGE_ROUTES` changed without `srv0-edge` deploy (no IngressRoute / SAN missing from `edge-tls`); check Certificate Ready/SANs, IngressRoutes, ExternalName alias `<ns>-<name>`, service/port; vps0 router missing `tls.certresolver=le` (note `plausible`) |
| ACME renewal fails | Port-80 tunnel path broken (`http-to-public-exposure` priority 100 / `home.*` SNI vs `<SERVICES_DOMAIN>`), solver priority 42 vs redirect 10 changed, `allow-acme-solver` 8089 blocked, cert-manager/solver unhealthy; inspect Challenge/Order in `edge` + Traefik logs |
| Public srv0 routes 404/502 after bootstrap/toggle | `BOOTSTRAP_PRIVATE_APPS` left `"true"` (global switch removes `websecure-proxy` from all public routes except `proxy:true`; per-route `bootstrapPrivate` unread); set `"false"` and redeploy `srv0-edge` |
| LAN/VPN blocked or ACME solver unreachable | Check edge `allow-traefik-ingress` ipBlocks (hub 80/8443; LAN/VPN 80/443 only), app-namespace `allow-traefik-ingress`, `private-access` ranges `<LAN_CIDR>`+`10.100.0.0/24`, Traefik pod label `app.kubernetes.io/name: traefik` |
| 403 from geoblock/CrowdSec or home can't reach edge | Country not allowlisted/unknown (fails closed); CrowdSec 28-day ban (AR-3 home WAN self-ban via `.env` probes) — check UI/`cscli decisions`; AppSec `too_many_args` on large JSON upload needs path-scoped exception |
| 502/503 from Traefik | ExternalName/port mismatch, app policy not allowing edge/Traefik, app pod not ready; inspect IngressRoute and Service/Endpoints |
| Plugin failure / CrowdSec TLS errors | srv0 aborts on plugin failure (`abortonpluginfailure=true`; vps0 does not set it); TLS errors after rotation mean pods hold old certs or CA changed — verify `crowdsec-cert-roll` patched the four workloads and five Secrets exist; don't replace `crowdsec-root-ca` without a CA rollout plan |

### Things that break the edge if changed accidentally

- **vps0 pinned Traefik IP `172.19.0.7`** — tunnel SNAT/FORWARD allows only this source; changing the subnet/IP or
  sharing the home-proxy source widens trust or breaks `home.*`.
- **vps0 `home.*` SNI/Host patterns and port 80** — hardcoded `home.<BASE_SERVICES_DOMAIN>` /
  `*.<home>.<BASE_SERVICES_DOMAIN>` must match `<SERVICES_DOMAIN>`; priority 100 beats catch-all 1. Adding a
  port-80 `/.well-known` interceptor (for example switching vps0 to HTTP-01) breaks srv0 HTTP-01 renewals;
  dropping `tlsChallenge=true` alone breaks vps0's own certificate issuance/renewal.
- **srv0 `websecure-proxy` PROXY trust / vps0 proxyProtocol** — changing `trustedIPs=10.99.0.1/32`,
  serversTransport `proxyProtocol`, or SNAT breaks real client IP for geoblock/CrowdSec/private-access/rates/logs.
- **srv0 edge NetworkPolicies** — removing hub 80/8443 cuts public home; adding 8443 for LAN/VPN exposes the
  proxy-protocol listener; removing LAN/VPN 443 cuts private routes; removing `allow-acme-solver` 8089 breaks
  HTTP-01.
- **`EDGE_ROUTES` / `edge-tls`** — only hostname inventory; don't hand-create routes/certs/wildcards/per-app certs;
  preserve deploy order; changing `SERVICES_DOMAIN` changes Host matches, SANs, and Authelia cookie domain; keep
  `d4ta.ingress.enabled: false` and `api@internal` special case.
- **Traefik lifecycle/RBAC/providers** — keep K3s Traefik addon disabled, keep Traefik namespaced to `edge` with no
  ClusterRole and providers restricted to `edge` + `allowExternalNameServices: true`, run `apply-traefik-crds.sh`
  before chart bumps. Never put non-cert Secrets in `edge` (AR-16).
- **Authelia dual source** — no personal groups/users in charts; deployment rules in `config/`; render vps0 config
  after edits; keep `/.well-known/acme-challenge/` and auth-domain bypasses; no forward-auth on Basic Auth/OIDC
  apps except the reviewed Grafana case.
- **CrowdSec PKI/role/AppSec** — keep long-lived root CA, scoped cert-roll Role/CronJob (5 Secrets, 4 workloads),
  path-scoped `crowdsec-bouncer-no-appsec` on D4TA FL0W upload (no host-wide exclusion), scoped whitelists.
- **vps0 socket proxies / geoblock config** — `dockerproxy-traefik` needs `containers/{id}/json` (AR-13); don't
  widen or share with Dozzle/logtfy. `GEOBLOCK_CONFIG_SUBSET` needs 6-space indentation under
  `spec.plugin.geoblock`; keep rate-limit and Authelia `/static` exemptions; don't remove `private-access` prepend
  or private websecure-only placement.

## 11. File map

| Concern | File |
|---|---|
| vps0 Compose: Traefik args/labels, socket proxies, dynamic file config (`home.*` passthrough, vps0 middlewares), Authelia/CrowdSec services, public app routers | `targets/vps0/compose/compose.yaml` (local gitignored overlay: `compose.private.yaml`) |
| vps0 Authelia base config / rule + user templates (real config under gitignored `config/vps0/authelia/`); render script | `targets/vps0/compose/files/authelia/configuration.base.yml`, `targets/vps0/config_template/authelia/{access_control.yml,users_database.yml}`, `scripts/render-vps0-authelia.sh` |
| vps0 CrowdSec acquisition/profile/whitelist; access-log rotation; tunnel rules | `targets/vps0/compose/files/crowdsec/{acquis.yaml,profiles.yaml,postoverflows/s01-whitelist/internal.yaml}`, `files/logrotate/traefik-access.conf`, `files/public-exposure/{apply-forwards.sh,forwards.conf,server-entrypoint.sh}` |
| srv0 self-managed Traefik HelmChart CR, listeners, RBAC, providers, plugins, PROXY trust, redirects; addon disabled / CRD helper | `targets/srv0/k3s-base/templates/traefik.yaml`, `scripts/k3s-server-config-common.yaml`, `scripts/apply-traefik-crds.sh` |
| Namespaces/PSA labels | `targets/srv0/k3s-base/templates/namespaces.yaml` |
| Edge NetworkPolicies (`allow-traefik-ingress`, `allow-acme-solver`) and app namespace ingress baselines | `targets/srv0/k3s-base/templates/namespace-ingress-policies.yaml` |
| App-specific ingress policies | app templates in `targets/srv0/k3s-apps/templates/` |
| cert-manager HelmChart + `letsencrypt-prod`/`staging` HTTP-01 issuers (priority 42) | `targets/srv0/k3s-base/templates/cert-manager.yaml` |
| srv0 Authelia HelmChart: OIDC clients, structural access rules, users/Postgres/Redis/Secrets | `targets/srv0/k3s-base/templates/authelia.yaml` |
| srv0 CrowdSec chart, long-lived CA/Issuer, leaf cert-roll CronJob + scoped Role, Web UI | `targets/srv0/k3s-base/templates/{crowdsec,crowdsec-pki,crowdsec-cert-roll,crowdsec-web-ui}.yaml` |
| `EDGE_ROUTES` inventory + edge values; generator; `edge-tls` cert; Middleware CRs; rate limits/`nextcloud-hsts` | `targets/srv0/k3s-edge/values.yaml`, `targets/srv0/k3s-edge/templates/{edge-routes.yaml,edge-certs.yaml,edge-middlewares.yaml,rate-limits.yaml}` |
| srv0 config templates (Authelia rules/users/OIDC secrets, LAN_CIDR, geoblock) | `targets/srv0/config_template/values.yaml` |
| Remote-access VPN (`10.100.0.0/24`) + DNS; design docs (`docs/deep-dives/public-exposure-tunnel.md`, `docs/deep-dives/remote-access-vpn.md`) | `targets/srv0/k3s-base/templates/vpn.yaml`, `docs/deep-dives/remote-access-vpn.md` |
| Grafana OIDC-only config + `CertificateUnhealthy` alert | `targets/srv0/k3s-base/templates/grafana.yaml`, `targets/srv0/k3s-base/files/alerting/grafana-rules.yaml` |
| OIDC client apps (immich, open-webui, headlamp, linkwarden, nextcloud, filebrowser) | `targets/srv0/k3s-apps/templates/{immich,open-webui,headlamp,linkwarden,nextcloud,nextcloud-oidc,filebrowser}.yaml`, `files/nextcloud-oidc-{seed,remote}.sh`, `docs/reference/apps.md#nextcloud-oidc` |
| Separate detection systems (Falco/OpenCanary); preflight/firewall | `targets/srv0/k3s-base/templates/falco.yaml`, `targets/srv0/k3s-apps/templates/opencanary.yaml`, `docs/reference/operations.md#detection`, `scripts/validate.sh`, `scripts/k3s-node-prep.sh` |
| Design docs and procedures | `docs/reference/platform.md#edge-and-routing`, `docs/reference/security.md`, `docs/reference/operations.md`, `docs/reference/apps.md` |
