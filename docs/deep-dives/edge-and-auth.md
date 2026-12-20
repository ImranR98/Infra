# Edge routing and authentication

Back to [docs index](../README.md).

This page explains both Traefik edges: **vps0** is the public entry point that terminates TLS for its own apps and
passes `home.*` TLS through to the home server; **srv0** is the private origin that terminates `home.*` TLS, owns
its certificate, and enforces the LAN/VPN split plus its own Authelia/CrowdSec/geoblock stack.

## The one-sentence version

Every public request lands on vps0's Traefik; vps0 terminates TLS and applies its own auth/IPS for its apps, or
forwards raw TLS for `home.*` over the public-exposure tunnel to srv0's Traefik, which terminates TLS with the
single exact-SAN `edge-tls` certificate and chooses public vs LAN/VPN-only routes from `edge.routes`.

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
 │ edge.routes: public → both listeners,             │
 │   private → websecure only + private-access       │
 │ geoblock/CrowdSec/Authelia → ExternalName → app   │
 │ Authelia (forward-auth + OIDC)  CrowdSec stack    │
 │ cert-manager: edge-tls via HTTP-01 via vps0:80    │
 └────────────────────────────────────────────────────┘
```

Placeholders: `<BASE_SERVICES_DOMAIN>` (`staging.example.org` in the vps0 template),
`<CLOUD_SERVICES_DOMAIN>` (`cloud.staging.example.org` there), and `<SERVICES_DOMAIN>` (`home.example.org` in the
srv0 template; srv0 hosts are `<KEY>.<SERVICES_DOMAIN>`). vps0's tunnel rules hardcode
`home.<BASE_SERVICES_DOMAIN>` and `*.home.<BASE_SERVICES_DOMAIN>`, so `<SERVICES_DOMAIN>` must sit under that
tree (typically `home.<BASE_SERVICES_DOMAIN>`). For WireGuard internals read
[Public-exposure tunnel](public-exposure-tunnel.md); for the user VPN (`10.100.0.0/24`) read
[Remote-access AmneziaWG VPN](remote-access-vpn.md).

## 1. Why two Traefik instances?

**vps0 (public edge)** has the public IP/DNS and per-host Let's Encrypt certs for vps0 apps
(`<HOST>.<CLOUD_SERVICES_DOMAIN>`, `<HOST>.<BASE_SERVICES_DOMAIN>`), runs public security controls, and owns the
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

- **TLS termination vs passthrough:** vps0 terminates its own apps' TLS; `home.*`
  is passed through raw so srv0 owns `edge-tls` and its security stack.
- **SNI vs HTTP Host:** `HostSNI()` matches the clear-text TLS ClientHello hostname
  in TCP passthrough routers; HTTP routers match `Host`/`Path` after termination.
- **PROXY protocol v2:** vps0 prepends the original client/destination IP/port
  for `home.*`; srv0 trusts it only from `10.99.0.1/32`.
- **Certs/ACME:** `edge-tls` is one exact-SAN cert from `edge.routes` (no
  wildcards). srv0 uses HTTP-01 via a priority-42 solver Ingress; vps0 per-host
  certs use TLS-ALPN-01 so it never intercepts srv0's port-80 challenges.
- **Forward-auth vs OIDC:** forward-auth asks Authelia per request and passes
  identity headers to an app with no login; OIDC makes the app a client that
  redirects to Authelia, exchanges a code and keeps its own session.
- **IngressRoute / ExternalName:** IngressRoutes select entrypoints, rules,
  ordered middlewares, backend Service and TLS Secret; `edge` ExternalName
  Services alias upstreams so namespaced Traefik needs no cross-namespace RBAC.
- **Middleware order:** earlier rejection short-circuits later middlewares
  (`private-access` is prepended to run first); router `priority` picks a router,
  middleware order picks the pipeline, and entrypoint HSTS wraps every router.

## 3. vps0 Traefik — the public edge

All in `targets/vps0/compose/compose.{edge,apps}.yaml` and `compose.configs.yaml` (deployed with `config/vps0/compose.env` and `config/vps0/authelia/`;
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
`--entryPoints.websecure.http.middlewares=hsts@file`. Inline file config (`configs.traefik_dynamic` in `compose.configs.yaml`) defines the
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
- `crowdsec-bouncer@file`: plugin v1.8.5, `crowdsecMode: stream`, LAPI `http://crowdsec:8080` (key
  `CROWDSEC_BOUNCER_KEY`), AppSec `http://crowdsec:7422`. The CrowdSec plugin's `forwardedheaderstrustedips` has
  `127.0.0.1/32` plus a Cloudflare CIDR list (so the plugin trusts forwarded headers from those ranges). Traefik
  core has no `forwardedHeaders.trustedIPs` configured and ignores incoming XFF by default; `compose.edge.yaml` says no
  vps0 host is Cloudflare-proxied (DNS-only). If a host is ever proxied, review both the plugin list and Traefik's
  own forwarded-header trust, and firewall the origin to Cloudflare only.
- `geoblock@file`: plugin `geoblock` v0.3.9, allowlist mode (`blackListMode: false`), `allowUnknownCountries:
  false`, API `https://get.geojs.io/v1/ip/country/{ip}`, `allowLocalRequests: true`; countries committed in
  `compose.configs.yaml` (`CA, TZ, US, GB`).
- `authelia@file`: `forwardAuth` to `http://authelia:9091/api/verify?rd=https://auth.<CLOUD_SERVICES_DOMAIN>/`,
  `maxResponseBodySize: 1048576`, `trustForwardHeader: true`, `authResponseHeaders` = `Remote-User, Remote-Groups,
  Remote-Name, Remote-Email`.

Traefik writes JSON access logs to `/var/log/traefik/access.log`; `traefik-logrotate` rotates at 100 MiB, keeps 10
compressed copies (`copytruncate`); CrowdSec tails this file. No auth/CrowdSec/Web UI port is published to the
host; those containers share the ordinary `vps0_admin`/`traefik` bridges (not `internal: true`), while app database
networks such as `vps0_auth_db` are internal.

## 4. srv0 Traefik — the private origin

**Self-managed HelmChart, not the K3s addon.** `targets/srv0/k3s/server-config-common.yaml` has `disable: [traefik]`.
`targets/srv0/chart/templates/base/network/traefik.yaml` is a pinned `helm.cattle.io/v1` HelmChart CR (namespace `base`,
`targetNamespace: edge`, `createNamespace: false`, `failurePolicy: abort`, `forceConflicts: true`) for chart
`traefik` (`https://traefik.github.io/charts`, version **42.2.0**, image
`rancher/mirrored-library-traefik:3.7.16`). The chart's `crds/` installs CRDs on first install; Helm does not
upgrade them, so before a chart bump run `bash scripts/apply-traefik-crds.sh` (fetches the CRDs for the exact
pinned chart version and applies them server-side with `--force-conflicts`). No CRD copy is kept. `network/ingress-*.yaml` gives `edge`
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
  security plugins), plugins geoblock `v0.3.9` / `crowdsec-bouncer-traefik-plugin` `v1.8.5`.
- **HSTS middleware name:** `edge-middlewares.yaml` defines Middleware `hsts` in namespace `edge`. Traefik's CRD
  provider refers to it as `edge-hsts@kubernetescrd` (`<NAMESPACE>-<NAME>@kubernetescrd`), which is exactly what
  `network/traefik.yaml` references on the secure entrypoints. `nextcloud-hsts` is separate.
- **PROXY trust:** `:8443` reads PROXY v2 only when the TCP peer is `10.99.0.1/32` (hub SNAT). vps0's
  `public-exposure-proxy` serversTransport prepends the browser's real IP/port; wrong trust means srv0
  ignores/misparses the header, breaking geoblock, CrowdSec, Authelia, `private-access`, logs, rates.

**`edge-tls` — one exact-SAN certificate for both secure listeners.**
`targets/srv0/chart/templates/edge/edge-certs.yaml` generates a cert-manager `Certificate` `edge-tls` in `edge`:
`secretName: edge-tls`, `issuerRef: {name: letsencrypt-prod, kind: ClusterIssuer}`, one exact `dnsNames` entry
`<EDGE_ROUTE_KEY>.<SERVICES_DOMAIN>`. Adding/removing a route key re-issues it on the next `srv0`
deploy. Every IngressRoute sets `tls.secretName: edge-tls`; both secure listeners serve the same cert, private
hostnames are in the SAN list too, and route placement/`private-access` is the gate. **No wildcards or per-app
certs.**

cert-manager (chart 1.21.3) in `security/cert-manager.yaml` defines `letsencrypt-prod` (and `letsencrypt-staging`)
ClusterIssuers using ACME **HTTP-01** with solver Ingress class `traefik` and annotations `router.entrypoints:
web`, `router.tls: "false"`, `router.priority: "42"` (beats the web→websecure redirect's priority 10). The solver
pod runs in `edge`; `allow-acme-solver` selects `acme.cert-manager.io/http01-solver: "true"` and allows ingress
from `edge`/Traefik on TCP **8089**. Challenge path: Let's Encrypt →
`http://<HOST>.<SERVICES_DOMAIN>/.well-known/acme-challenge/...` → vps0:80 `http-to-public-exposure` (priority 100)
→ tunnel → srv0:80 → solver Ingress (priority 42) → solver pod:8089. srv0 also has self-signed `k3s-local-ca`/
`ca-issuer` and the staging issuer; `edge-tls` uses `letsencrypt-prod`.

## 5. The `edge.routes` model (`targets/srv0/chart/`)

`targets/srv0/chart/values.yaml` is the **only srv0 hostname inventory**. Machine-specific values
(`platform.domain`, `platform.network.lanCidr`, `edge.geoblockConfigSubset`, `crowdsec.bouncerKey`) come from
`config/srv0/values.yaml` as a later `-f`; the single `srv0` chart carries the edge templates. Each key is a hostname label: host =
`<KEY>.<SERVICES_DOMAIN>`:

```yaml
edge:
  routes:
    tv:
      exposure: public
      service: {name: jellyfin, namespace: apps, port: 8096}
      middlewares: [crowdsec-bouncer, jellyfin-ratelimit]
```

**Generated by `edge-routes.yaml`:**

1. **ExternalName Services:** every unique `(namespace, name)` referenced by a route/rule `service` gets Service
   `<NAMESPACE>-<NAME>` in `edge`, type `ExternalName`, `externalName: <NAME>.<NAMESPACE>.svc.cluster.local`, port
   `http` with the given port.
2. **IngressRoutes** (one per host, plus `<HOST>-edge-proxy` only when bootstrap mode splits `proxy: true` rules):
   entrypoints `websecure` always, `websecure-proxy` if `exposure: public` and not in bootstrap mode, `web` if
   optional `route.http` (unused). Rules match `Host(<KEY>.<SERVICES_DOMAIN>)` AND `PathPrefix(<PATH>)` (default `pathType`/path
   `/`) or `Path(<PATH>)` for `pathType: Exact`; no `rules` → one implicit `/` rule. Rule `middlewares`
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
- `edge.bootstrapPrivateApps` / `proxy: true`: global first-boot switch. When `false` (normal), every public host
  is on both secure listeners and `proxy: true` is inert. When `true`, public main IngressRoutes drop
  `websecure-proxy` and rules with `proxy: true` split into `<HOST>-edge-proxy` on both listeners (today only
  `opodsync` `/register.php`). Leave it `false` normally.

**Adding/changing/removing a route:** deploy the workload + Service in `base`/`apps`/`apps-privileged` (or add a
vps0 Compose app + labels); add one `edge.routes.<LABEL>` entry with `exposure`, `service`, `middlewares` (and
`rules` for path-specific backends/middlewares, `private: true` for a private path); choose auth (forward-auth,
OIDC/app-native, or `exposure: private`) and put deployment-specific Authelia rules in `config/`, never charts;
deploy `srv0` (see [Operations: deploy](../reference/operations.md#deploy)).
The deploy re-renders `edge-tls` SANs and cert-manager reissues via HTTP-01; removing a key
removes SAN, IngressRoute, and unreferenced ExternalName Services. Service/port/middleware-only changes update the
IngressRoute without changing cert names.

## 6. Middlewares and security layers

### srv0 Middleware CRs (namespace `edge`)

| Name | File | Purpose / settings |
|---|---|---|
| `geoblock` | `edge-middlewares.yaml` | `geoblock` v0.3.9; allowlist via `https://get.geojs.io/v1/ip/country/{ip}`; `allowLocalRequests: true`, `allowUnknownCountries: false`, `blackListMode: false` + `edge.geoblockConfigSubset` from `config/srv0/values.yaml`; monthly update |
| `crowdsec-bouncer` | `edge-middlewares.yaml` | plugin v1.8.5; `crowdsecMode: stream`; LAPI `https://crowdsec-service.<PLATFORM>.svc.cluster.local:8080`, `crowdsecLapiTLSInsecureVerify: "true"` deliberate, key from values; AppSec `http://crowdsec-appsec-service.<PLATFORM>.svc.cluster.local:7422/`; trusted forwarded IP `127.0.0.1/32` |
| `crowdsec-bouncer-no-appsec` | `edge-middlewares.yaml` | same plugin, `crowdsecappsecenabled: false`; only D4TA FL0W upload path |
| `forwardauth-authelia` | `edge-middlewares.yaml` | `forwardAuth` `http://authelia.base.svc.cluster.local/api/authz/forward-auth`, `trustForwardHeader: true`, copies `Remote-User`, `Remote-Groups`, `Remote-Email`, `Remote-Name` |
| `private-access` | `edge-middlewares.yaml` | `ipAllowList` `<LAN_CIDR>` + `10.100.0.0/24`; auto-prepended private routes/rules |
| `local-no-store` / `hsts` | `edge-middlewares.yaml` | `Cache-Control: no-store` on HA `/local/community`; HSTS `stsSeconds: 15552000`, includeSubdomains/preload false; referenced by entrypoints as `edge-hsts@kubernetescrd` (`edge` namespace + `hsts`) |
| `auth-ratelimit` / `ntfy-ratelimit` / `admin-ratelimit` / `jellyfin-ratelimit` | `rate-limits.yaml` | per-IP: 20/s burst 60 (Authelia `/api` only, `/static` exempt); 20/s 50; 20/s 50; 25/s 50 |
| `nextcloud-hsts` | `rate-limits.yaml` | `stsSeconds: 15552000` on Nextcloud rules |

vps0 file middlewares (`hsts`, `authelia`, `geoblock`, `crowdsec-bouncer`, `@file`) plus Docker-label middlewares
`redirect-to-https`, `ikom-redirect-rewrite`, private-overlay redirect. Rate limits use the forwarded client IP
(PROXY-protocol-recovered on 8443 from the trusted hub).

### Composition per route (`edge.routes` examples)

- `tv` (Jellyfin): `[crowdsec-bouncer, jellyfin-ratelimit]`; no geoblock or forward-auth; app-native auth.
- `immich` / `music` / `links`: `[crowdsec-bouncer, geoblock]`; native/OIDC app auth, no forward-auth.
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
   srv0 OIDC clients (`chart/templates/base/security/authelia/`): `immich`, `open-webui`, `headlamp`, `linkwarden`,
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

**srv0** (`chart/templates/base/security/authelia/`, chart `authelia` 0.11.23, image 4.39.28, namespace `base`):

- Structural rules (in order, first match wins, `default_policy: deny`): (1) `*.<SERVICES_DOMAIN>` resource
  `^/\.well-known/acme-challenge/.*$` → `bypass`; (2) bypass for `tv`, `ha`, `music`, `immich`, `links`, `auth`;
  (3) `opodsync` `^/register\.php$` → `two_factor`, then `opodsync` → `bypass`; (4) `grafana` `^/api/health$` →
  `bypass`; (5) deployment rules from `authelia.accessControlRules` in `config/srv0/values.yaml` (Helm templating
  allowed; inserted before catch-all); (6) catch-all `*.<SERVICES_DOMAIN>` → `two_factor` for `group:admins`.
- Users from `authelia.usersDatabase` in `config/srv0/values.yaml` → Secret `authelia-users` mounted at
  `/config/users/users-database.yaml`; `_HASHED` OIDC secrets → Secret `authelia-oidc-secrets` at `/secrets/oidc`.
  Postgres + Redis deploy in the same template with `nfs-apps` PVCs (`authelia-db-pvc`, `authelia-session-pvc`).
  Secret inputs are hashed into a pod annotation so Secret-only changes roll the pod.
- Sessions 12 h inactivity / 7 days expiry (synced with vps0); regulation 3 retries / 120 s / 1 h ban; TOTP issuer
  `<SERVICES_DOMAIN>`; log level debug for logtfy login notifications. `allow-authelia-internal` plus base
  `allow-traefik-ingress` control access.

**vps0** (`targets/vps0/authelia/configuration.base.yml`, Compose service `authelia`):

- Base rules: `default_policy: deny`, `auth.<CLOUD_SERVICES_DOMAIN>` bypass, catch-all `*.<CLOUD_SERVICES_DOMAIN>`
  `two_factor` for `group:admins`, marker `# __AUTHELIA_ACCESS_RULES__`.
- `targets/vps0/authelia/render.sh` (run on vps0) inserts `config/vps0/authelia/access_control.yml` at the marker,
  substitutes `CLOUD_SERVICES_DOMAIN` and the four Authelia secrets from `config/vps0/compose.env`, and writes
  `${COMPOSE_STATE_DIR}/authelia/config/configuration.yml` mode 0600. Run before `docker compose up`. First match
  wins; base bypass rules above the marker take precedence.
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
| LAPI/bouncer | HTTP `crowdsec:8080`, AppSec HTTP `crowdsec:7422`; key in Compose env | TLS LAPI via `crowdsec-root-ca-issuer`; bouncer `https://crowdsec-service.<PLATFORM>.svc.cluster.local:8080` with `crowdsecLapiTLSInsecureVerify: "true"` deliberate; AppSec HTTP `crowdsec-appsec-service...:7422`; key in values/Secret/Middleware CR |
| UI | `crowdsec-web-ui` on `crowdsec.<CLOUD_SERVICES_DOMAIN>` behind full stack; machine password in Compose env | `crowdsec-web-ui` on `crowdsec.<SERVICES_DOMAIN>` behind `admin-ratelimit,crowdsec-bouncer,forwardauth-authelia,geoblock`; password from `crowdsec-secrets`, mounts `crowdsec-root-ca`, scrapes LAPI/agent/AppSec metrics |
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

**CrowdSec PKI/rotation (srv0).** `security/crowdsec-pki.yaml` creates self-signed `ClusterIssuer
crowdsec-root-ca-selfsigned`, 10-year CA `Certificate crowdsec-root-ca` (`isCA: true`, `commonName: crowdsec-ca`,
secret `crowdsec-root-ca`, ECDSA P-256, `duration: 87600h`, `renewBefore: 8760h`), and namespaced `Issuer
crowdsec-root-ca-issuer`. The chart's bundled 90-day CA renewed at the same instant as all leaves and stranded
LAPI/agents (2026-11-21), so leaves rotate under the long-lived CA. Pods read TLS files at startup;
`security/crowdsec-cert-roll.yaml` (CronJob `23 * * * *`, `concurrencyPolicy: Forbid`) hashes the five Secrets
(`crowdsec-root-ca`, `crowdsec-lapi-tls`, `crowdsec-agent-tls`, `crowdsec-appsec-client-tls`,
`crowdsec-appsec-server-tls`) and patches annotation `checksum/crowdsec-pki` onto `deployment/crowdsec-lapi`,
`deployment/crowdsec-appsec`, `deployment/crowdsec-web-ui`, `daemonset/crowdsec-agent` so the stack rolls together.
Its Role only `get`s those five Secrets and `get`/`patch`es those three named Deployments and one DaemonSet.

### Geoblock, rate limits, HSTS/headers

- Both edges run `geoblock` v0.3.9 allowlist (`blackListMode: false`), rejecting unknown countries,
  `allowLocalRequests: true`, API `https://get.geojs.io/v1/ip/country/{ip}` (srv0's
  `edge-middlewares.yaml` uses the same geoblock API). vps0 countries are committed in
  `compose.configs.yaml`; srv0 expects `edge.geoblockConfigSubset` in `config/srv0/values.yaml` inserted at 6-space indentation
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
  middleware is defined in the `srv0` chart edge templates.
- **Falco** (eBPF syscall sensor in `platform`) and **OpenCanary** (honeypot in `apps-privileged`) are separate
  detection systems, not part of the Traefik/Authelia/CrowdSec edge; see
  [Operations: detection](../reference/operations.md#detection) and [Security](../reference/security.md).

## 9. End-to-end walkthroughs

- **vps0 public app:** DNS → vps0:443 → Docker router terminates per-host TLS →
  `websecure` HSTS → CrowdSec bouncer/AppSec → Authelia forward-auth (`/api/verify`)
  → geoblock → app over `vps0_admin`. Failures separate at TLS (cert/resolver),
  early reject (CrowdSec/geoblock), or login loop (Authelia rules/cookies).
- **srv0 public app (`home.*`):** DNS → vps0 SNI passthrough (no decrypt/cert/
  middleware) → `10.99.0.2:8443` with PROXY v2 → tunnel (SNAT `10.99.0.1`) →
  srv0 hostPort DNAT → edge policy allows hub on 8443 → `websecure-proxy` trusts
  PROXY v2 and terminates `edge-tls` → route middlewares → `edge` ExternalName →
  app Service; app-namespace ingress admits only edge Traefik.
- **srv0 private route:** on `websecure` only and auto-prepended with
  `private-access` (`<LAN_CIDR>` + VPN). LAN/VPN reach it directly; a public
  request via vps0 passthrough lands on `:8443` where the private host has no
  route (404), and misattached `private-access` still returns 403 using the real
  PROXY-protocol source IP. A `private: true` path on a public host is on both
  listeners but gated by `private-access`.
- **HTTP→HTTPS + ACME:** vps0 own hosts redirect priority 1 on `web` (cert via
  TLS-ALPN-01). `http-to-public-exposure` (priority 100) forwards plain HTTP for
  `home.*` to srv0:80; srv0 redirects to HTTPS (priority 10) except cert-manager's
  solver Ingress (priority 42 → solver pod:8089, allowed by `allow-acme-solver`).
  `CertificateUnhealthy` alerts when `edge-tls` is not Ready or expires within
  21 days.

## 10. Operations and troubleshooting

### Read-only inspection

**vps0 (Compose host):**

```bash
sudo docker logs traefik --tail=100
sudo docker logs authelia --tail=100
sudo docker logs crowdsec --tail=100
sudo docker exec crowdsec cscli decisions list
sudo docker exec crowdsec cscli metrics
curl --noproxy '*' -skI https://docker.<CLOUD_SERVICES_DOMAIN>/
openssl s_client -connect <VPS0_IP>:443 -servername docker.<CLOUD_SERVICES_DOMAIN> \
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
openssl s_client -connect <SRV0_LAN_IP>:443 -servername tv.<SERVICES_DOMAIN> \
  </dev/null 2>/dev/null | openssl x509 -noout -ext subjectAltName
```

Deploy: `bash scripts/apply-traefik-crds.sh` before a Traefik chart bump (and first install); wait for Helm
controller/rollout and `Certificate edge-tls` after `srv0`; run `targets/vps0/authelia/render.sh` and redeploy vps0
after Authelia changes. See [Operations: deploy](../reference/operations.md#deploy).

### Common failure modes

| Symptom | Likely cause / check |
|---|---|
| Redirect loop / repeated login redirects | Authelia rule order (first match wins, default deny), stale vps0 rendered config (rerun `targets/vps0/authelia/render.sh`), cookie/domain mismatch, missing auth-domain bypass (portal relies on it) |
| App loads but API writes/XHR fail or redirect to portal | Authelia forward-auth in front of HTTP Basic Auth on `Authorization` — use app-native auth or app-specific sidecar; also check OIDC redirect URI/client-secret |
| All clients look like `10.99.0.1`; geoblock/CrowdSec/rates wrong; private route 403 publicly | PROXY trust mismatch: check vps0 `public-exposure-proxy` `proxyProtocol.version: 2`, srv0 `trustedIPs=10.99.0.1/32`, tunnel SNAT source `10.99.0.1`; check Traefik logs for PROXY errors |
| New host 404 or wrong cert | `edge.routes` changed without a `srv0` deploy (no IngressRoute / SAN missing from `edge-tls`); check Certificate Ready/SANs, IngressRoutes, ExternalName alias `<NS>-<NAME>`, service/port; vps0 router missing `tls.certresolver=le` (note `plausible`) |
| ACME renewal fails | Port-80 tunnel path broken (`http-to-public-exposure` priority 100 / `home.*` SNI vs `<SERVICES_DOMAIN>`), solver priority 42 vs redirect 10 changed, `allow-acme-solver` 8089 blocked, cert-manager/solver unhealthy; inspect Challenge/Order in `edge` + Traefik logs |
| Public srv0 routes 404/502 after bootstrap/toggle | `edge.bootstrapPrivateApps` left `"true"` (global switch removes `websecure-proxy` from all public routes except `proxy:true`); set `"false"` and redeploy `srv0` |
| LAN/VPN blocked or ACME solver unreachable | Check edge `allow-traefik-ingress` ipBlocks (hub 80/8443; LAN/VPN 80/443 only), app-namespace `allow-traefik-ingress`, `private-access` ranges `<LAN_CIDR>`+`10.100.0.0/24`, Traefik pod label `app.kubernetes.io/name: traefik` |
| 403 from geoblock/CrowdSec or home can't reach edge | Country not allowlisted/unknown (fails closed); CrowdSec 28-day ban (AR-3 home WAN self-ban via `.env` probes) — check UI/`cscli decisions`; AppSec `too_many_args` on large JSON upload needs path-scoped exception |
| 502/503 from Traefik | ExternalName/port mismatch, app policy not allowing edge/Traefik, app pod not ready; inspect IngressRoute and Service/Endpoints |
| Plugin failure / CrowdSec TLS errors | srv0 aborts on plugin failure (`abortonpluginfailure=true`; vps0 does not set it); TLS errors after rotation mean pods hold old certs or CA changed — verify `crowdsec-cert-roll` patched the four workloads and five Secrets exist; don't replace `crowdsec-root-ca` without a CA rollout plan |

### Things that break the edge if changed accidentally

- **vps0 pinned Traefik IP `172.19.0.7`** — tunnel SNAT/FORWARD allows only this source; changing the subnet/IP or
  sharing the home-proxy source widens trust or breaks `home.*`.
- **vps0 `home.*` SNI/Host patterns and port 80** — hardcoded `home.<BASE_SERVICES_DOMAIN>` /
  `*.home.<BASE_SERVICES_DOMAIN>` must match `<SERVICES_DOMAIN>`; priority 100 beats catch-all 1. Adding a
  port-80 `/.well-known` interceptor (for example switching vps0 to HTTP-01) breaks srv0 HTTP-01 renewals;
  dropping `tlsChallenge=true` alone breaks vps0's own certificate issuance/renewal.
- **srv0 `websecure-proxy` PROXY trust / vps0 proxyProtocol** — changing `trustedIPs=10.99.0.1/32`,
  serversTransport `proxyProtocol`, or SNAT breaks real client IP for geoblock/CrowdSec/private-access/rates/logs.
- **srv0 edge NetworkPolicies** — removing hub 80/8443 cuts public home; adding 8443 for LAN/VPN exposes the
  proxy-protocol listener; removing LAN/VPN 443 cuts private routes; removing `allow-acme-solver` 8089 breaks
  HTTP-01.
- **`edge.routes` / `edge-tls`** — only hostname inventory; don't hand-create routes/certs/wildcards/per-app certs;
  preserve deploy order; changing `platform.domain` changes Host matches, SANs, and Authelia cookie domain; keep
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
  widen or share with Dozzle/logtfy. `edge.geoblockConfigSubset` needs 6-space indentation under
  `spec.plugin.geoblock`; keep rate-limit and Authelia `/static` exemptions; don't remove `private-access` prepend
  or private websecure-only placement.

## 11. File map

| Concern | File |
|---|---|
| vps0 Compose: Traefik args/labels, socket proxies, dynamic file config (`home.*` passthrough, vps0 middlewares), Authelia/CrowdSec services, public app routers | `targets/vps0/compose/compose.{edge,apps,configs}.yaml` (local gitignored overlay: `compose.private.yaml`) |
| vps0 Authelia base config / rule + user templates (real config under gitignored `config/vps0/authelia/`); render script | `targets/vps0/authelia/configuration.base.yml`, `targets/vps0/config_template/authelia/{access_control.yml,users_database.yml}`, `targets/vps0/authelia/render.sh` |
| vps0 CrowdSec acquisition/profile/whitelist; access-log rotation; tunnel rules | `targets/vps0/compose/files/crowdsec/{acquis.yaml,profiles.yaml,internal-whitelist.yaml}`, `files/traefik-access-logrotate.conf`, `files/public-exposure/{apply-forwards.sh,forwards.conf,server-entrypoint.sh}` |
| srv0 self-managed Traefik HelmChart CR, listeners, RBAC, providers, plugins, PROXY trust, redirects; addon disabled / CRD helper | `targets/srv0/chart/templates/base/network/traefik.yaml`, `targets/srv0/k3s/server-config-common.yaml`, `scripts/apply-traefik-crds.sh` |
| Namespaces/PSA labels | `targets/srv0/chart/templates/base/cluster/namespaces.yaml` |
| Edge NetworkPolicies (`allow-traefik-ingress`, `allow-acme-solver`) and app namespace ingress baselines | `targets/srv0/chart/templates/base/network/ingress-*.yaml` |
| App-specific ingress policies | app templates in `targets/srv0/chart/templates/apps/` |
| cert-manager HelmChart + `letsencrypt-prod`/`staging` HTTP-01 issuers (priority 42) | `targets/srv0/chart/templates/base/security/cert-manager.yaml` |
| srv0 Authelia HelmChart: OIDC clients, structural access rules, users/Postgres/Redis/Secrets | `targets/srv0/chart/templates/base/security/authelia/` |
| srv0 CrowdSec chart, long-lived CA/Issuer, leaf cert-roll CronJob + scoped Role, Web UI | `targets/srv0/chart/templates/base/security/{crowdsec,crowdsec-pki,crowdsec-cert-roll,crowdsec-web-ui}.yaml` |
| `edge.routes` inventory + edge values; generator; `edge-tls` cert; Middleware CRs; rate limits/`nextcloud-hsts` | `targets/srv0/chart/values.yaml`, `targets/srv0/chart/templates/edge/{edge-routes.yaml,edge-certs.yaml,edge-middlewares.yaml,rate-limits.yaml}` |
| srv0 config templates (Authelia rules/users/OIDC secrets, platform.network.lanCidr, geoblock) | `targets/srv0/config_template/values.yaml` |
| Remote-access VPN (`10.100.0.0/24`) + DNS; design docs (`docs/deep-dives/public-exposure-tunnel.md`, `docs/deep-dives/remote-access-vpn.md`) | `targets/srv0/chart/templates/base/services/vpn.yaml`, `docs/deep-dives/remote-access-vpn.md` |
| Grafana OIDC-only config + `CertificateUnhealthy` alert | `targets/srv0/chart/templates/base/observability/grafana.yaml`, `targets/srv0/chart/files/alerting/grafana-rules.yaml` |
| OIDC client apps (immich, open-webui, headlamp, linkwarden, nextcloud, filebrowser) | `targets/srv0/chart/templates/apps/` (immich/ folder; per-app files), `files/nextcloud/{seed,remote}.sh`, `docs/reference/apps.md#nextcloud-oidc` |
| Separate detection systems (Falco/OpenCanary); preflight/firewall | `targets/srv0/chart/templates/base/security/falco.yaml`, `targets/srv0/chart/templates/apps/opencanary.yaml`, `docs/reference/operations.md#detection`, `scripts/validate.sh`, `scripts/k3s-node-prep.sh` |
| Design docs and procedures | `docs/reference/platform.md#edge-and-routing`, `docs/reference/security.md`, `docs/reference/operations.md`, `docs/reference/apps.md` |
