# Edge reference

Lookup details for the two Traefik edges. For the walkthrough, read [Edge, TLS,
and auth](../guide/06-edge-tls-and-auth.md).

## Listeners and ownership

| Edge | Listener / port | Exposure | Notes |
|---|---|---|---|
| `vps0` | `web` :80 | Internet | HTTP→HTTPS; `home.*` HTTP passthrough for ACME |
| `vps0` | `websecure` :443 | Internet | TLS termination for vps0 apps; raw TLS passthrough for `home.*` |
| `srv0` | `web` :80 hostPort | Cluster, LAN, VPN, hub | Redirect + cert-manager HTTP-01 |
| `srv0` | `websecure` :443 hostPort | Cluster, LAN, VPN | Public and private routes |
| `srv0` | `websecure-proxy` :8443 hostPort | Hub `10.99.0.1/32` only | Public `home.*`; expects PROXY v2 |

`vps0` Traefik uses the Docker provider through `dockerproxy-traefik`, ACME via
TLS-ALPN-01, file middlewares (`authelia`, `crowdsec-bouncer`, `geoblock`), a
catch-all HTTP→HTTPS redirect, and a TCP router for `home.*` passthrough to
`10.99.0.2:8443`. Access logs are rotated by `traefik-logrotate`.

`srv0` Traefik is installed by the `srv0` chart as a pinned HelmChart CR into
`edge` (`targets/srv0/chart/templates/base/network/traefik.yaml`). It runs as a
DaemonSet with hostPorts and no Service, has namespaced RBAC (`rbac.namespaced:
true`, one Role/RoleBinding, no ClusterRole), and enables only the CRD and
Ingress providers watching `namespaces: [edge]` with ExternalName backends.
Gateway/HTTPRoute providers are disabled. The K3s Traefik addon is disabled in
`targets/srv0/k3s/server-config-common.yaml`.

Traefik CRD lifecycle: the upstream chart's `crds/` installs them on first
install, but Helm does not upgrade CRDs. `scripts/apply-traefik-crds.sh` reads
the pinned chart version from the HelmChart, renders its CRDs, and applies them
server-side with `--force-conflicts`. Run it before first install and before a
Traefik chart bump; the repo keeps no CRD copy.

## `edge.routes`

`edge.routes` in `targets/srv0/chart/values.yaml` is the single hostname map.
Each key is the hostname label; the value supports:

| Field | Meaning |
|---|---|
| `exposure: public` | Attach to `websecure` and `websecure-proxy` |
| `exposure: private` | Attach only to `websecure`; prepend `private-access` |
| `service` | Upstream `{name, namespace, port}` (becomes an `ExternalName` alias in `edge`) |
| `internal` | Traefik internal service such as `api@internal` |
| `middlewares` | Ordered middleware list for the host route |
| `rules` | Path-specific rules with `path`, optional `pathType`, optional `service` override, `middlewares`, optional `private: true`, optional `proxy: true` |

The chart generates `edge-tls` SANs, one `IngressRoute` per host, and one
`ExternalName` Service per upstream. Private whole-app routes are kept off
`websecure-proxy`; `private: true` on a public-host path prepends
`private-access`. Middleware order is authoritative in the map; look there for
the current composition rather than copying a list into docs.

Current `edge.routes` entries and middleware lists are in
`targets/srv0/chart/values.yaml`; validate renders them. New routes:
[Publish an app or route](../how-to/publish-an-app.md).

## Certificate and TLS

`edge-certs.yaml` creates cert-manager Certificate `edge-tls` in `edge` with
exact SANs for the host keys, issued by `letsencrypt-prod` via HTTP-01. No
wildcards or per-app certificates. The HTTP-01 solver Ingress lives in `edge`
so the namespaced Ingress provider can serve it. A changed `edge.routes` issues
the new SAN on the next `srv0` deploy; check `kubectl -n edge get certificate
edge-tls`.

## Middlewares, auth, and edge controls

Middleware CRs live in `edge`:
`geoblock`, `crowdsec-bouncer`, `crowdsec-bouncer-no-appsec`,
`forwardauth-authelia`, `local-no-store`, `private-access`, `hsts`, plus
rate-limit middlewares in `rate-limits.yaml`. Route-level composition uses
these names in `edge.routes`.

- **Authelia:** structural access rules in charts; personal users/groups in
  `config/srv0/values.yaml` (srv0) and `config/vps0/authelia/` (vps0, rendered
  by `targets/vps0/authelia/render.sh`). Do not add personal groups to charts.
  OIDC apps use Authelia as provider; apps doing HTTP Basic Auth must not be
  stacked behind forward-auth on the same header.
- **vps0 public apps:** routed by Compose labels; some use Authelia
  forward-auth, some rely on app-native auth (see the Compose file and AR-14).
- **CrowdSec:** vps0 Compose tails Traefik access logs and runs AppSec; srv0
  chart runs LAPI, agent, AppSec, separate Web UI, long-lived CA, and scoped
  cert-roll CronJob. `crowdsec-bouncer-no-appsec` is used only for the D4TA
  FL0W upload path.
- **Rate limits:** Authelia `/api`, ntfy, and CrowdSec/Traefik admin dashboards
  have per-IP limits; they are defense in depth alongside CrowdSec/Authelia.
  Grafana and Jellyfin are exempt because their web UIs fetch many hashed
  assets and startup API calls in one burst, where a 429 breaks loading; Grafana
  remains behind CrowdSec, geoblock, and forward-auth, Jellyfin behind
  CrowdSec and its app authentication.

## srv0 edge namespace

`edge` is a security boundary, not a deployment unit. It exists so Traefik can
have namespaced RBAC and `edge`-only providers instead of a ClusterRole with
cluster-wide Secret read. Residual risk AR-16: Traefik can read Secrets in
`edge`. Only `edge-tls` and temporary cert-manager material belong there;
validation rejects application Secrets in `edge`. See
[decision 0006](../decisions/0006-edge-namespace-and-namespaced-traefik.md).

## Edge troubleshooting checks

```bash
# kubectl unlocked in another terminal
kubectl -n edge get certificate,ingressroute,middleware
kubectl -n edge describe certificate edge-tls
kubectl get networkpolicy -n edge
```

- LAN/VPN 403 → check `private-access` ranges and websecure-only attachment.
- Public 404/502 → check `websecure-proxy` attachment, PROXY trust from
  `10.99.0.1/32`, generated IngressRoute/ExternalName, and app Service.
- Certificate not ready → check SANs, solver Ingress/policy, vps0 HTTP
  passthrough, and cert-manager logs.
- Auth loop/conflict → check Authelia rules, forward-auth vs OIDC, Basic Auth.
- CrowdSec issue → check LAPI/AppSec connectivity, whitelists, and scoped
  exceptions; never widen AppSec exclusions host-wide.
