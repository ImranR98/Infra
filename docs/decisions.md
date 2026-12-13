# Decisions and invariants

Short records of the choices that are easy to accidentally undo. Details live in the
linked pages.

## K3s on srv0, Compose elsewhere

`srv0` runs Kubernetes because its app set uses Deployments, edge routes,
cert-manager, PVCs, and NetworkPolicies. The satellites are simple enough for Compose.
The public-exposure client stays a Compose sidecar so it survives a K3s outage. See
[Architecture](architecture.md).

## Multi-node capable

The bootstrap currently creates one control-plane node, but the cluster keeps embedded
etcd, `wireguard-native` flannel, the join script, and the descheduler so additional
nodes can be added. Other Kubernetes nodes may exist but are not shown in the target
table. The Main-data owner is a singleton. See
[Platform: multi-node](platform.md#multi-node).

## Two security edges

`vps0` protects public traffic that terminates there; `srv0` protects its own origin
and the `home.*` tree. Both run Authelia, CrowdSec, and geoblock. The duplication is
deliberate: each host stays independently defensible. See
[Public edge](public-edge.md).

## Owncast stays retired

Owncast was removed in `1466c988` and is not part of the app set. If it is ever
needed again, use the pre-`febce497` token sidecar, not Authelia forward-auth.

Owncast's admin UI and API use HTTP Basic Auth (`admin` plus the admin password)
on `/admin` and `/api/admin`. Authelia's forward-auth also treats the
`Authorization` header as an authentication strategy, so the two layers fight over
the same header. Authelia can reject the browser's Owncast credentials with a 401,
or answer an XHR/navigation with a 302/303 to the auth portal. The admin page can
load while API writes fail, and fetch calls can follow the redirect and receive the
portal HTML instead of JSON. This is the two-Basic-Auth failure described in
[Owncast issue #2653](https://github.com/owncast/owncast/issues/2653) and
[discussion #2645](https://github.com/owncast/owncast/discussions/2645); the
[Jellyfin/Authelia discussion #8611](https://github.com/authelia/authelia/discussions/8611)
shows the same header conflict. The token sidecar was the project's chosen
workaround after Authelia proved incompatible; `febce497` briefly reintroduced
Authelia on the admin paths and regressed it. The admin-only variant is known not
to work; do not repeat it.

The last working pattern was the `owncast-auth` sidecar, introduced in
`de71603c` and hardened in `384f3ce5` (deleted in `febce497`; recover it with
`git show febce497^:targets/vps0/compose/files/owncast-auth/auth.py`). It is a
small forward-auth service that checks its own `owncast_token` cookie or `?token=`
parameter, compares the token in constant time, and returns 200/401 without
touching `Authorization`, so Owncast's Basic Auth still works. Add it to the
`traefik` network with `<<: *hardening`, a digest-pinned Python image, and
`OWNCAST_ACCESS_TOKEN` from `config/vps0/compose.env`. Apply the `owncast-auth`
middleware to the admin router, or to every route if the viewer must also be
private; keep the viewer public only if that is intentional. Owncast's own admin
password remains the app-level gate either way.

RTMP is separate: Traefik's TCP router can terminate TLS and match the host, but
Authelia and CrowdSec HTTP middlewares do not apply. Protect ingest with a strong
stream key and, where possible, restrict port 1935 at the host firewall. Do not
put `authelia@file` on an Owncast router.

## NFS retained

NFS latency is accepted because several apps share bulk data and the observability
stores. `local-apps` covers SQLite/POSIX workloads and the static `hostpath` PVs pin
the Main tree. See [Platform: storage](platform.md#storage).

## One exact-SAN edge certificate from one route map

`EDGE_ROUTES` in `targets/srv0/k3s-edge/values.yaml` is the only hostname
inventory. The `srv0-edge` release generates the `edge-tls` SANs, the
`IngressRoute`s, and the `edge`-namespace ExternalName aliases in one pass. There are no wildcards,
per-app certificates, or separate public/private host lists. Private whole-app
routes are gated by `websecure`-only placement plus the `private-access`
middleware. See [Public edge](public-edge.md).

## Self-managed, namespaced Traefik edge

The k3s Traefik addon is disabled. `srv0-base` owns the pinned `traefik` chart
HelmChart CR and installs it into `edge`; `srv0-edge` owns the routing layer.
The upstream chart's `crds/` installs the CRDs, and
`scripts/apply-traefik-crds.sh` applies them on upgrades. Traefik watches only
`edge`, has one namespaced Role/RoleBinding, and uses ExternalName aliases to
reach `base`/`apps` Services. The chart ClusterRole, base/apps Secret reads, and
the Gateway API provider is gone. Do not re-enable the addon or add a
cluster-scoped Traefik Role.

## App egress is broad at L3; ingress is the boundary

`apps` uses one default-deny egress, DNS/internet, same-namespace egress, apiserver,
and `base/ntfy`. App-to-app acceptance is decided by each destination's
`deny-all-ingress` plus explicit allows, not by a per-app egress matrix. This keeps
the policy set small; a new app is reachable only from Traefik until it gets an
explicit ingress allow.

## The egress proxy is two-tier and opt-in, not transparent

`base/egress-proxy` has a strict `:3128` allowlist and a broad `:3129` listener for
apps that fetch arbitrary user-supplied content. In `enforce` mode opted-in pods
lose direct 80/443 egress; unlabelled apps stay direct. Telemetry is denied on both
listeners. A workload with its own SSRF-safe fetch path is listed as a direct
exception; this is weaker than a transparent/CNI FQDN policy but avoids per-pod
iptables, TLS interception, or a CNI migration. DNS filtering is separate and
intentionally not part of this deploy.

## Native app pods keep a security baseline

Owned app Deployments/StatefulSets disable service-account token automount unless
they use the API, disable privilege escalation, drop `ALL` capabilities with explicit
adds, and use `RuntimeDefault` seccomp. `apps` warns on PSA restricted violations
without enforcing, because root/s6/hostNetwork holdouts are legitimate. `validate.sh`
fails on regressions in the owned templates.

## Edge rate limits are defense in depth

Authelia, ntfy, and the admin dashboards carry Traefik per-IP rate limits. They
complement CrowdSec and Authelia regulation; they are not a substitute for either.

## Base egress is default-deny

`base` allows DNS, same-namespace, internet 80/443, apiserver, kubelet metrics from
Alloy, Alloy→app metrics, and app health probes. It does not allow base→LAN or
general base→app/kube-system traffic. See `docs/platform.md` and
`targets/srv0/k3s-base/templates/base-egress.yaml`.

## Hardware is fixed

The board and backends are fixed in the charts, not selected through a profile. See
[Platform: hardware](platform.md#hardware).

## Renovate keeps Infra manual

App repos auto-merge non-major updates; Infra image/chart PRs stay a manual rollout
gate. See [Operations: updates](operations.md#updates).

## Multi-module apps ship as one suite

A multi-module app ships one chart, one host and one config checkout; do not split it
into per-module hosts or deployment names. See
[Apps: D4TA](apps.md#d4ta-multi-module-suite).

## MTU and VPN notifications are deliberate

The public-exposure MTU watcher and VPN connection notifications exist for real
production reasons. See [Tunnels](tunnels.md).

## Alerting is Grafana-native

Grafana unified alerting evaluates the provisioned rules and posts directly to the
in-cluster ntfy Service with its built-in `grafana` webhook template. Prometheus is
the datasource only; Alertmanager and the old ntfy bridge were retired. Grafana's
legacy database rules were cleared during the migration so they cannot double-send.
Grafana is critical: an external watchdog on `vps0` checks its `/api/health`, and the
rules' `DatasourceError` state covers a Prometheus datasource outage. A stuck
Grafana alert scheduler with a healthy HTTP endpoint remains an accepted gap. See
[Observability](observability.md#alerting).

## Cert rotation stays least-privilege

CrowdSec certificate rotation uses the `crowdsec-cert-roll` CronJob, whose Role can
read only the five cert Secrets and patch only the four CrowdSec workloads. A
namespace-wide Reloader was evaluated and rejected: its controller must list/watch all
Secrets in `base`, which would expose Authelia, Grafana, Renovate and ntfy secrets.

## Upstream charts before custom templates

Official upstream project charts and maintained `bjw-s/app-template` are preferred
over hand-written Deployments. The NFS server keeps its tiny Alpine image because
the popular containerized alternative has not been updated since 2020.

The node-upgrade controller uses the official Rancher release manifests through
`scripts/apply-system-upgrade-controller.sh`. The official chart ships no Plan CRD
and binds the controller to `cluster-admin`; the release manifests include the CRD
and upstream's least-privilege RBAC, so the script applies those without vendoring
the 72 KB CRD.

See [Platform: Helm](platform.md#helm).

## srv0-base is rendered by Helm, applied by kubectl

`srv0-base` deliberately has no Helm release Secret in `base`. Use
`scripts/apply-srv0-base.sh`; it runs `helm template` and
`kubectl apply --server-side --force-conflicts`. A plain
`helm upgrade --install srv0-base` would recreate a release Secret containing
every rendered Secret value. The chart still uses Helm templating and
dependencies; only the release storage is gone. `srv0-apps` and `srv0-edge`
remain Helm releases.

## Backups are label-driven

The backup set follows PVC labels rather than disk layout. See
[Platform: storage](platform.md#storage) and
[Operations: backups](operations.md#backups).
