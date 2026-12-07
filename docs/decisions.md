# Decisions and invariants

Short records of the choices that are easy to accidentally undo. Details live in the
linked pages.

## K3s on srv0, Compose elsewhere

`srv0` runs Kubernetes because its app set uses Deployments, Gateway routes,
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

## NFS retained

NFS latency is accepted because several apps share bulk data and the observability
stores. `local-apps` covers SQLite/POSIX workloads and the static `hostpath` PVs pin
the Main tree. See [Platform: storage](platform.md#storage).

## User-facing apps skip Authelia

These apps have their own auth and deliberately have no forward-auth filter. Home
Assistant is also LAN/VPN-only. See [Apps: user-facing apps](apps.md#user-facing-apps).

## Nextcloud OIDC username is the account key

Nextcloud uses `user_oidc` with `mapping-uid=preferred_username` and `unique-uid=0`,
so the Authelia username is the Nextcloud UID. `NEXTCLOUD_ADMIN_USER` must match an
Authelia username; the chart fails otherwise. The OIDC identity attaches to the
existing local admin account, preserving files, shares, calendars and app passwords.
Other Authelia users are auto-provisioned as normal Nextcloud users. Authelia groups
are not synced to Nextcloud; additional Nextcloud admins are promoted in Nextcloud.

## Home Assistant is private-only

Home Assistant has host devices (`NET_ADMIN`/`NET_RAW`, ConBee/BT) and all-LAN
egress. It stays on `websecure` with `private-access`; public exposure would be a
larger risk than the app-to-app paths this stack accepts.

## One exact-SAN edge certificate

`edge-tls` covers the union of `PUBLIC_HOSTS`/`PRIVATE_HOSTS` and is attached to both
secure listeners. There are no wildcards or per-app certificates. Private whole-app
routes are gated by `websecure`-only placement plus the `private-access` middleware.
See [Public edge](public-edge.md).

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
listeners. Linkwarden keeps direct fallback because its monolith archiver uses an
internal SSRF proxy with a direct connection; Playwright/safeFetch still use the
broad proxy. This is weaker than a transparent/CNI FQDN policy but avoids per-pod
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
Alloy, Alloy→app metrics, and the Jellyfin health probe. It does not allow base→LAN
or general base→app/kube-system traffic. See `docs/platform.md` and
`targets/srv0/k3s-base/templates/base-egress.yaml`.

## Hardware is fixed

The board and backends are fixed in the charts, not selected through a profile. See
[Platform: hardware](platform.md#hardware).

## Frigate model is downloadable

The detector model is fetched at pod start and digest-verified, not committed. See
[Apps: Frigate model](apps.md#frigate-model).

## Renovate keeps Infra manual

App repos auto-merge non-major updates; Infra image/chart PRs stay a manual rollout
gate. See [Operations: updates](operations.md#updates).

## Multi-module apps ship as one suite

D4TA is the current example; its modules share one host, chart, and config checkout.
See [Apps: D4TA](apps.md#d4ta-multi-module-suite).

## MTU and VPN notifications are deliberate

The public-exposure MTU watcher and VPN connection notifications exist for real
production reasons. See [Tunnels](tunnels.md).

## ComfyUI is optional

ComfyUI is committed but commented out and not deployed. See
[Apps: optional ComfyUI](apps.md#optional-comfyui-on-pc).

## Alerting is Grafana-native

Grafana unified alerting evaluates the provisioned rules and posts directly to the
in-cluster ntfy Service with its built-in `grafana` webhook template. Prometheus is
the datasource only; Alertmanager and the old ntfy bridge were retired. Grafana's
legacy database rules were cleared during the migration so they cannot double-send.
Grafana is now critical: Uptime Kuma on vps0 checks its `/api/health` externally,
and the rules' `DatasourceError` state covers a Prometheus datasource outage. A
stuck Grafana alert scheduler with a healthy HTTP endpoint remains an accepted
gap. See [Observability](observability.md#alerting).

## Cert rotation stays least-privilege

CrowdSec certificate rotation uses the `crowdsec-cert-roll` CronJob, whose Role can
read only the five cert Secrets and patch only the four CrowdSec workloads. A
namespace-wide Reloader was evaluated and rejected: its controller must list/watch all
Secrets in `base`, which would expose Authelia, Grafana, Renovate and ntfy secrets.

## Upstream charts before custom templates

Official upstream project charts and maintained `bjw-s/app-template` are preferred
over hand-written Deployments. Two replacements stay custom because the upstream
alternative is worse:

- the system-upgrade controller keeps its least-privilege RBAC; Rancher's chart binds
  it to `cluster-admin`;
- the NFS server keeps its tiny Alpine image; the popular containerized alternative
  has not been updated since 2020.

See [Platform: Helm](platform.md#helm).

## Backups are label-driven

The backup set follows PVC labels rather than disk layout. See
[Platform: storage](platform.md#storage) and
[Operations: backups](operations.md#backups).
