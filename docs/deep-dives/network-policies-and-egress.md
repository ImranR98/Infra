# Network policies and egress

Back to [docs index](../README.md).

This page explains how srv0 decides which packets may move between pods, from
pods to the internet, and from the LAN, VPN, or public-exposure tunnel to
Traefik: K3s NetworkPolicies are default-deny allowlists in the workload
namespaces (`base`, `apps`, `apps-privileged`, `platform`, `edge`,
`kube-system`; `system-upgrade` has no policies), the host firewall trusts the
cluster CIDRs and forwards LAN clients to
Traefik's hostPorts, and an explicit Squid forward proxy in `base` gives apps a
logged, allowlisted route to the internet.

The tunnel NAT, VPN host-netns rules, and Traefik routes/middleware live in
[Public-exposure tunnel](public-exposure-tunnel.md),
[Remote-access VPN](remote-access-vpn.md), and
[Edge routing and authentication](edge-and-auth.md). This page connects them
to the Kubernetes and host packet gates. Snippets use `<SERVICES_DOMAIN>`,
`<LAN_CIDR>`, and `<BIGPC_HOST>` as placeholders.

## The one-sentence version

Traffic is allowed only if **every layer agrees**: the srv0 host firewall must
pass the packet, the source namespace's egress policy must allow the
destination, and the destination namespace's ingress policy must allow the
source; for internet access, a labelled app is additionally forced through
Squid on `egress-proxy.base.svc.cluster.local:3128` (allowlist) or `:3129`
(arbitrary URLs).

```text
                  srv0 host: firewalld + K3s network-policy controller
                  ┌─────────────────────────────────────────────────┐
                  │ default zone: 80/443/6443/2379/2380/5001/8472,   │
                  │ 51820, 51821, 10250 open; 9100 dropped          │
                  │ trusted: 10.42.0.0/16 pods, 10.43.0.0/16        │
                  │ Services, 10.100.0.0/24 VPN; lan-to-pods allow  │
                  └─────────────────────────────────────────────────┘
 Internet/LAN/VPN/hub
   │ hostPort DNAT 80/443/8443        │ pod CIDR 10.42.0.0/16
   ▼                                  ▼
 edge: Traefik DaemonSet       ┌───────────────────────────────────┐
 (pod network + hostPorts)     │ base / apps / apps-privileged /   │
   │ ExternalName + Service     │ platform: deny-all ingress +      │
   ▼                           │ allow-traefik-ingress; deny egress│
 app/base/platform Service ───►│ + baseline allows                  │
                               └───────────────────────────────────┘
              │ direct (unlabelled) or proxy 3128/3129
              ▼
   base/egress-proxy (Squid) ──► Internet
```

## 1. Kubernetes networking and NetworkPolicy basics

- Pod CIDR `10.42.0.0/16`; Service CIDR `10.43.0.0/16` (K3s defaults; not
  overridden in `server-config-common.yaml`). kube-dns resolves Service names;
  Service ClusterIPs DNAT to backend pod IPs. Flannel `wireguard-native` is the
  CNI; there is no Cilium/eBPF policy engine, only standard
  `networking.k8s.io/v1` NetworkPolicies enforced by K3s.
- **hostPort** keeps the pod in its netns and installs host-side DNAT preserving
  the real client source (Traefik 80/443/8443, Mosquitto 8883/9001, OpenCanary).
  **hostNetwork** shares the node netns and CNI NetworkPolicies do not apply:
  Syncthing (AR-18), `d4ta-blocker`, `remote-access-amneziawg`/`-dns`, and the
  `csi-driver-nfs` node plugin. Traefik and OpenCanary are not hostNetwork.
- NetworkPolicies are namespaced allowlists: `podSelector` selects pods in the
  policy namespace; `namespaceSelector` + `podSelector` in one item is AND, as
  two items it is OR; `ipBlock` matches literal CIDRs (LAN/VPN/hub/gateway/
  internet); combined `ports` restrict destination ports. Once a policy selects
  a pod for a direction, only the union of matching rules is allowed — policies
  never add denies. Each workload namespace therefore has `deny-all-ingress`
  (`podSelector: {}`), and `base`/`apps`/`apps-privileged` have `deny-egress`
  plus named allows; `system-upgrade` has no policies.

## 2. Host and CNI plumbing on srv0

`scripts/k3s-node-prep.sh` configures the host firewall once per node. On
firewalld (srv0 uses firewalld + SELinux, `docs/reference/security.md`):

1. Opens in the **default zone**: `80/tcp`, `443/tcp` (Traefik), `6443/tcp`
   (apiserver), `2379/2380` (etcd, mTLS), `5001` (k3s embedded registry),
   `8472/udp` (flannel VXLAN), `51820/udp` + `51821/udp` (flannel WireGuard),
   `10250/tcp` (kubelet; cross-node Alloy scrapes are SNAT'd to the peer LAN IP,
   and kubelet requires auth, anonymous is 401).
2. Adds `10.42.0.0/16`, `10.43.0.0/16`, `10.100.0.0/24` to the **`trusted`
   zone**. Without them firewalld rejects forwarded pod traffic; the script
   says removing trust once broke DNS and all pod-to-pod traffic ("tried and
   reverted"). The VPN subnet is trusted because `ra-amneziawg0` appears at
   runtime without a zone. Pod-to-LAN is contained at the CNI by egress
   NetworkPolicies instead.
3. Adds a default-zone rich rule dropping TCP `9100` (node-exporter is
   unauthenticated; Alloy scrapes it on the pod network where pod CIDR trust
   applies).
4. Creates firewalld policy **`lan-to-pods`** (ingress default zone, egress
   `trusted`, target `ACCEPT`): the LAN zone does not forward to the unzoned
   pod bridge, so LAN clients need this to reach Traefik's hostPorts. Host input
   rules (including the 9100 drop) stay unchanged. On UFW hosts it falls back to
   `ufw allow` for the same CIDRs/ports and `ufw deny 9100/tcp`.

`pubexp-client0` gets raw `INPUT`/`FORWARD` accepts from the Compose sidecar;
see [Public-exposure tunnel](public-exposure-tunnel.md).

## 3. Namespace ingress model

`targets/srv0/chart/templates/base/network/ingress-*.yaml` gives the workload namespaces
a default-deny ingress policy plus a Traefik allow (`system-upgrade` has no
policies):

| Namespace | Baseline ingress | Notes |
|---|---|---|
| `base` | `deny-all-ingress`, `allow-traefik-ingress` from `edge` Traefik pods | Component policies add internal/metrics/ntfy/egress-proxy allows. |
| `apps` | `deny-all-ingress`, `allow-traefik-ingress` from `edge` Traefik pods | Per-app policies add DB/service access and a few consumer allows. |
| `apps-privileged` | `deny-all-ingress`, `allow-traefik-ingress` from `edge` Traefik pods | Same baseline; HA/Frigate/Mosquitto/qBittorrent/D4TA/OpenCanary/FileBrowser/Syncthing. |
| `platform` | `deny-all-ingress`, `allow-traefik-ingress` from `edge` Traefik pods | CrowdSec, NFS, Falco, Alloy, node-exporter, VPN components have explicit policies. |
| `edge` | `deny-all-ingress`, `allow-traefik-ingress` selecting only Traefik pods | Plus `allow-acme-solver` (edge Traefik → solver pod `8089`). |
| `kube-system` | `deny-all-ingress`, `allow-coredns`, `allow-coredns-metrics`, `allow-metrics-server` | DNS 53/UDP+TCP from any source; CoreDNS metrics `9153` from `base`; metrics-server `10250` from any source. |
| `system-upgrade` | none | Created by `cluster/namespaces.yaml`; no NetworkPolicy baseline or allows. |

In `base`, `apps`, `apps-privileged`, and `platform`, `allow-traefik-ingress`
selects `podSelector: {}` and allows ingress only from `edge` pods labelled
`app.kubernetes.io/name: traefik`, with no port restriction. The **destination**
pod's ingress policy remains the fine-grained gate: app-to-app L3 egress is
broad, but a destination without an explicit ingress rule only accepts
Traefik (from its namespace `deny-all-ingress`).

### Edge ingress boundary

The `edge` policy selects Traefik pods and has four `from` items:

```yaml
- from:
    - namespaceSelector: {}        # pods in any namespace
  ports: [TCP 80, 443, 8000, 8443]
- from:
    - ipBlock: {cidr: 10.99.0.1/32}  # public-exposure hub
  ports: [TCP 80, 8443]
- from:
    - ipBlock: {cidr: 10.100.0.0/24} # remote-access VPN clients
  ports: [TCP 80, 443]
- from:
    - ipBlock: {cidr: <LAN_CIDR>}    # LAN browsers, TVs
  ports: [TCP 80, 443]
```

Why: pods in any namespace reach Traefik's HTTP(S) entrypoints; the test is
pods-only, not external IPs. Tunnel hub `10.99.0.1/32` reaches `80` and
`8443` because `8443` is the public-exposure listener expecting PROXY protocol
from the hub's SNAT address. LAN/VPN are excluded from `8443` so local clients
cannot bypass public-edge assumptions or forge PROXY headers (LAN/VPN reach
only `80/443`). VPN `10.100.0.0/24` keeps its real `10.100.0.x` source via VPN
`RETURN` rules ([Remote-access VPN](remote-access-vpn.md)). Private routes
also carry `private-access` (`ipAllowList` `<LAN_CIDR>` + VPN), independent of
this policy. Tunnel flow: [Public-exposure tunnel](public-exposure-tunnel.md)
and [Edge routing](edge-and-auth.md).

### Destination-side fine-grained policies (examples)

- `apps`: `immich-server`/`immich-worker`→Postgres/Valkey/ML and
  `immich-machine-learning`←Immich instance pods; `nextcloud` and `linkwarden`
  bundle their Postgres/Meilisearch/Redis dependencies inside the same pod (the
  legacy `*-postgresql`/`*-meilisearch`/pipelines/Redis Services remain as
  compatibility aliases, but no separate pod-to-pod ingress policies are needed
  for those components). `jellyfin:8096`←`arr-stack`/`seerr` services and
  `platform/infra-health-exporter`/`<LAN_CIDR>` (kubelet readiness probes come
  from the node LAN IP). The arr-stack pod is one workload; its `radarr`,
  `sonarr`, `prowlarr`, `seerr`, and `flaresolverr` containers share localhost.
- `apps-privileged`: `mosquitto`←HA on `1883/8883/9001` and Frigate on `1883`;
  `frigate`←HA on `5000/8554`; `qbittorrent:8080`←the arr-stack pod/containers.
  D4TA adds `d4ta-home:8080`←other modules, `d4ta-dscpln:3300`←`d4ta-flow`,
  `d4ta-blocker:8794`←`d4ta-home` (host-network intent).
- `base`: `ntfy:3000` publisher allowlist; `prometheus:9090`/`loki:3100`←
  `base`+`platform`; `egress-proxy`←`apps`/`apps-privileged` on `3128/3129`;
  cert-manager metrics←`platform` Alloy; Authelia←its own pods.
- `platform`: `nfs-server:2049`←`<LAN_CIDR>`+`10.42.0.0/16`; CrowdSec LAPI←
  agent/AppSec/Web UI; Alloy memberlist `12345`; node-exporter `9100`, Falco
  `8765`, and `infra-health-exporter` `9101`←Alloy; kube-state-metrics `8080`←
  `platform`; `d4ta-flow:8085`←`platform` Alloy.

## 4. Apps and apps-privileged egress containment

`targets/srv0/chart/templates/base/network/egress-apps.yaml` (namespace `apps`) and
`targets/srv0/chart/templates/base/network/egress-apps-privileged.yaml` (namespace
`apps-privileged`) define nearly identical baselines starting with
`deny-egress` (`podSelector: {}`, `Egress`). These add allows (selecting all
pods except `app NotIn [opencanary]` unless noted):

1. **DNS** — `kube-system` pods `k8s-app: kube-dns`, UDP/TCP 53.
2. **Same namespace** — pods with `app NotIn [opencanary]`.
3. **Cross-namespace apps** — `apps`↔`apps-privileged` all pods. L3 is broad;
   destination ingress is the boundary, so an unlisted destination still rejects.
4. **Cluster services** (`allow-cluster-services-egress`): `10.43.0.1/32` TCP
   `443` and `6443` (apiserver Service VIP and post-DNAT port); `<LAN_CIDR>`
   TCP `6443` (apiserver after DNAT); `base` pod `app: ntfy` TCP `3000`.
5. **Internet** (`allow-internet-egress`): `0.0.0.0/0` **except** `10.0.0.0/8`,
   `172.16.0.0/12`, `192.168.0.0/16`, `169.254.0.0/16`, `100.64.0.0/10` on TCP
   `80`, `443`, and FCM `5228/5229/5230` only. Private ranges block LAN/internal.
   The selector excludes `opencanary` always; in `enforce` it also excludes pods
   labelled `egress-proxy: "true"` and Home Assistant
   (`app.kubernetes.io/name: home-assistant`) in both app namespaces so they
   cannot bypass the proxy.
6. **Forward proxy** (`allow-egress-proxy`): to `base` pod `app: egress-proxy`
   TCP `3128/3129`. Selects all apps except opencanary in `log-only`; selects
   only `egress-proxy: "true"` pods in `enforce`.
7. **Proxy exceptions**: `allow-homeassistant-egress-proxy` (`app.kubernetes.io/
   name: home-assistant`; chart lacks `podLabels`) and `apps`'
   `allow-linkwarden-egress-proxy` (`app: linkwarden`) allow `3128/3129` in any
   mode. Home Assistant is excluded from direct internet in `enforce`, so it
   relies on the proxy; Linkwarden stays unlabelled and keeps direct egress as
   fallback (its monolith archiver intentionally stays direct).

### Exceptions and why each exists

- **qBittorrent** (`apps-privileged`): `allow-qbittorrent-egress` allows
  `0.0.0.0/0` minus private ranges with **no port restriction** (arbitrary
  public BitTorrent ports). Its `qbittorrent-wg` init brings up the
  public-exposure tunnel in the pod netns so public traffic leaves via vps0. No
  proxy env/label.
- **Home Assistant**: `allow-homeassistant-lan-egress` allows all protocols/
  ports to `<LAN_CIDR>` for LAN integrations. No `hostNetwork` (no mDNS/HomeKit/
  Cast discovery per comment), so policy applies. Main container uses broad
  proxy env; `integration-update` init uses strict `egress-proxy-env` for GitHub
  downloads. **Frigate**: LAN only TCP `554`/`8554` (RTSP cameras) plus strict
  proxy env on the app container and `ensure-model` init; `copyconfig` and
  `clear-preview-cache` init containers have no proxy env.
- **D4TA home → hostNetwork blocker**: `allow-d4ta-home-blocker-egress` allows
  `app: d4ta-home` to `10.42.0.1/32:8794`. The hostNetwork blocker listens via
  `PORT_BLOCKER_HOST=10.42.0.1` (CNI gateway), so a pod selector cannot match
  it. The rule is duplicated in both templates; D4TA runs in `apps-privileged`.
- **D4TA FL0W agents/ADB** (`d4ta-0.1.9.tgz`,
  `templates/d4ta-networkpolicies.yaml`): `d4ta-flow-agent-egress` allows
  `10.99.0.1/32` (vps0 archive agent via tunnel) and `<BIGPC_HOST>/32` (bigpc
  agent) TCP `8788`; `d4ta-flow-adb-egress` allows `<LAN_CIDR>` TCP `5555`/`5037`
  (Quest wireless ADB) when `flow.egress.lanCidr` is set. `10.99.0.1` is inside
  `10.0.0.0/8`, so the baseline internet rule misses it.
- **Open WebUI → bigpc llama.cpp**: `apps/allow-open-webui-to-llama-cpp` allows
  `app.kubernetes.io/component: open-webui` to `<BIGPC_HOST>/32:8080`; the
  selectorless `llama-cpp` Service points at bigpc via a hand-managed
  EndpointSlice outside the pod network.
- **OpenCanary**: `opencanary-egress` in `apps-privileged` is standalone: DNS
  to kube-dns 53/UDP+TCP, and TCP `443` to `0.0.0.0/0` except `10.0.0.0/8`,
  `172.16.0.0/12`, `192.168.0.0/16`. It has no proxy env, is excluded from every
  broad baseline policy via `app NotIn [opencanary]`, and must not inherit
  cluster/internet allows.

### Why broad `10.42/10.43` egress was not restored

An old allow to `10.42.0.0/16` and `10.43.0.0/16` also reached every Service in
`base` and `kube-system`. Current rules keep broad **app-to-app** L3 between
`apps` and `apps-privileged` while restricting other destinations to apiserver
+ `base/ntfy`. Destination ingress still gates each service, and the narrower
L3 is defense in depth: a compromised app cannot attempt NFS, Authelia, or a
future base/kube-system Service unless explicitly allowed. `docs/reference/security.md`
records that app→NFS/Authelia/other-namespace destinations are blocked.

## 5. Base egress model

`targets/srv0/chart/templates/base/network/egress-base.yaml` has `deny-egress`
(`podSelector: {}`) plus exactly four allow policies:

1. **`allow-dns-egress`** — `kube-system/kube-dns` UDP/TCP 53.
2. **`allow-base-namespace-egress`** — `podSelector: {}` in `base` (destination
   ingress still gates each service).
3. **`allow-internet-egress`** — `0.0.0.0/0` minus `10/8`, `172.16/12`,
   `192.168/16`, `169.254/16`, `100.64/10` on TCP `80`, `443`, and
   `5228/5229/5230` (cert-manager ACME, CrowdSec CAPI, Grafana dashboards,
   Renovate GitHub/registries, ntfy push providers).
4. **`allow-apiserver-egress`** — `10.43.0.1/32` TCP `443`/`6443`, and
   `<LAN_CIDR>` TCP `6443` (post-DNAT apiserver path).

Base is not simply "trusted": a compromised base pod reaches other base pods,
the apiserver, and public internet it needs, but **not** general
`apps`/`apps-privileged`/`kube-system` Services or LAN hosts (except apiserver
6443 on `<LAN_CIDR>`). Alloy→app scrapes, kubelet scrapes, and Jellyfin health
probes belong to **`platform`** (`network/egress-platform.yaml` + destination allows);
the `network/egress-base.yaml` header comment mentions them under "base", but base's
actual rules are only these four.

## 6. The egress proxy in detail

### Deployment and network placement

`targets/srv0/chart/templates/base/network/egress-proxy.yaml` creates in `base`:
ConfigMap **`egress-proxy-config`** (`squid.conf`); Deployment
**`egress-proxy`** (one replica, `Recreate`, digest-pinned
`ubuntu/squid:7.2-26.04`, root entrypoint drops privileges, read-only root,
drop `ALL` caps + five setup caps, no SA token, `small` tier); Service
**`egress-proxy`** (`3128` `proxy`, `3129` `proxy-broad`); and NetworkPolicy
**`allow-apps-egress-proxy`** (ingress only from `apps`/`apps-privileged` on
`3128/3129`).

It is an **explicit HTTP(S) forward proxy**: apps opt in via
`HTTP_PROXY`/`HTTPS_PROXY`/config; no transparent interception. HTTPS uses
`CONNECT host:443`; Squid sees the hostname, not TLS plaintext, and does not
decrypt TLS. `cache deny all`, `forwarded_for delete`, `pinger_enable off` (no
`NET_RAW`). Its own outbound traffic is governed by `network/egress-base.yaml`.

### Listeners and ACLs

```text
http_port 3128 name=strict    # allowlist only
http_port 3129 name=broad     # arbitrary HTTP/HTTPS except telemetry
```

Both listeners first enforce `Safe_ports` TCP `80/443/8443/5228/5229/5230`
(non-CONNECT denied to other ports), `SSL_ports` `443/8443/5228/5229/5230`
(`CONNECT` denied to other ports), and `telemetry_dst` denied on both:
`www.google-analytics.com`, `sentry.servarr.com`, `sentry.sonarr.tv`,
`sentry.io`, `surveyserver.nextcloud.com`, `insights.navidrome.org`,
`analytics.home-assistant.io`, `checkpoint.prisma.io`.

In **`enforce`** mode: `broad_port` (`:3129`) allows any HTTP/HTTPS destination
except telemetry/port checks; `strict_port` (`:3128`) allows shared
**`common_dst`** (`.github.com`, `.githubusercontent.com`, `.githubassets.com`,
`.<SERVICES_DOMAIN>`) plus the union of **all** app groups below. Squid's config
has no per-source/pod mapping, so every `:3128` client gets the union, not only
its own app's group:

| ACL group | Domains |
|---|---|
| `frigate_dst` | `.frigate.video`, `.ntfy.sh` |
| `jellyfin_dst` | `.jellyfin.org`, `.themoviedb.org`, `.tmdb.org`, `.thetvdb.com`, `.opensubtitles.com`, `.opensubtitles.org`, `.omdbapi.com`, `.musicbrainz.org`, `.coverartarchive.org`, `.fanart.tv`, `.trakt.tv`, `.subdl.com` |
| `navidrome_dst` | `.navidrome.org`, `.last.fm`, `.audioscrobbler.com`, `.spotify.com` |
| `nextcloud_dst` | `.nextcloud.com`, `api.pwnedpasswords.com` |
| `radarr_dst`, `sonarr_dst`, `seerr_dst` | radarr: `.servarr.com`, `.themoviedb.org`, `.tmdb.org`, `.trakt.tv`; sonarr: `.sonarr.tv`, `.thetvdb.com`, `.themoviedb.org`, `.tmdb.org`, `.trakt.tv`, `.thexem.info`; seerr: `.themoviedb.org`, `.tmdb.org`, `.npmjs.org` |
| `immich_dst` | `.huggingface.co`, `.hf.co`, `.openstreetmap.org`, `.immich.app`, `.immich.cloud` |
| `fmd_dst`, `fmdstats_dst` | `.fmd-foss.org`, `.gitlab.com`, `.googleapis.com`, `.push.apple.com`, `.push.services.mozilla.com`, `.notify.windows.com` |
| `logtfy_dst`, `d4ta_dst` | logtfy: `.ntfy.sh`; d4ta: `.ntfy.sh`, `.googleapis.com`, `.push.apple.com`, `.push.services.mozilla.com`, `.notify.windows.com` |
| `headlamp_dst` | `.headlamp.dev` |
| `homeassistant_alerts_dst` | `alerts.home-assistant.io` |

The comment notes broad apps (Linkwarden, Opodsync, FreshRSS, Prowlarr,
FlareSolverr, Home Assistant, Open WebUI) are not in strict groups because
`:3129` allows any destination. `http_access deny all` is last.

In **`log-only`** mode (anything other than `enforce`), Squid uses
`http_access allow all` after the shared port/telemetry denies. Both listeners
allow every non-telemetry destination and app NetworkPolicies keep direct
internet egress as fallback; observe the Squid log, add missing strict ACLs,
then switch to `enforce`. **Where the mode is read:** `network/egress-proxy.yaml`
(Squid), `network/egress-apps.yaml` (apps NetworkPolicy), and
`network/egress-apps-privileged.yaml` (apps-privileged). `_proxy.tpl` does not read it.
The committed default lives in `targets/srv0/config_template/values.yaml`
as `platform.network.egressProxyMode: "enforce"`.

### ConfigMaps, env vars, and NO_PROXY

`chart/templates/base/network/egress-proxy-env.yaml` renders four ConfigMaps from
`_proxy.tpl`: `egress-proxy-env` (strict `:3128`) and `egress-proxy-broad-env`
(`:3129`), each in `apps` and `apps-privileged`, setting both cases of
`HTTP_PROXY`, `HTTPS_PROXY`, `NO_PROXY`, and `no_proxy`. Native Deployments use
`envFrom` referencing the rendered ConfigMaps (`infra.proxyEnvFrom`/`Broad`, or
inline `configMapRef` entries for apps/arr-stack.yaml, apps/fmd.yaml, apps/fmd-stats.yaml, apps/freshrss.yaml and apps/opodsync.yaml). Chart workloads that
set env entries directly use `infra.proxyEnv`/`Broad` (Seerr, Headlamp, Home
Assistant, Open WebUI), and Immich uses the map helpers; Home Assistant's
`integration-update` init also uses `egress-proxy-env` via `envFrom`. D4TA's
chart has its own helpers using `d4ta.proxy.strictConfigMap`/`broadConfigMap`.

Node apps set `NODE_USE_ENV_PROXY=1` where supported (Immich server, Seerr, FMD
Stats, Linkwarden, D4TA modules via `proxy.nodeUseEnvProxy: true`) because Node
fetch/undici ignores proxy env otherwise. Node `https.request` (TAG5 web-push)
ignores it, so `tags` stays direct. Apps ignoring the standard variables need
proxy settings in their own config
([Apps](../reference/apps.md#special-cases), [Operations](../reference/operations.md#egress-proxy)).

`infra.noProxy` expands to:

```text
localhost,127.0.0.1,::1,
10.0.0.0/8,10.99.0.1,<BIGPC_HOST>,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,100.64.0.0/10,
.svc,.cluster.local,
nextcloud,nextcloud-postgresql,mosquitto,frigate,jellyfin,radarr,sonarr,prowlarr,
qbittorrent,seerr,open-webui,open-webui-redis,open-webui-pipelines,llama-cpp,
linkwarden,linkwarden-postgresql,linkwarden-meilisearch,immich-server,
immich-machine-learning,immich-postgresql,immich-valkey,authelia,ntfy,grafana,
prometheus,loki,headlamp,filebrowser,navidrome,opodsync,freshrss,syncthing,
d4ta-home,d4ta-flow,d4ta-tags,d4ta-watxt,d4ta-dscpln,d4ta-blocker,logtfy,renovate,
crowdsec-service,crowdsec-agent-service,crowdsec-appsec-service,
cert-manager-webhook,egress-proxy,tvtrack
```

Loopback and pod/cluster/LAN/CGNAT ranges keep app-to-app, Service, and LAN
traffic direct; `.svc`/`.cluster.local` plus explicit names cover hostname
matchers. `10.99.0.1` and `<BIGPC_HOST>` are explicit because Node's
`EnvHttpProxyAgent` does not treat CIDRs as host bypasses (D4TA FL0W reaches
agents at `10.99.0.1:8788`/`<BIGPC_HOST>:8788`; Open WebUI reaches llama.cpp).
Public `*.<SERVICES_DOMAIN>` hosts are intentionally **not** bypassed
(`docs/reference/platform.md`; the `_proxy.tpl` comment saying otherwise is stale).
Strict apps still reach them via `common_dst`'s `.<SERVICES_DOMAIN>`; broad apps
use `:3129`. ConfigMap env vars are injected at container start, so restart
pods after changing NO_PROXY/proxy URL.

### Who uses which proxy mode

| Workload (namespace) | Proxy setup | Notes |
|---|---|---|
| Nextcloud, Jellyfin, Navidrome, Immich, Frigate, Logtfy, FMD, FMD Stats, Seerr, Headlamp, Filebrowser, Radarr, Sonarr, D4TA home/dscpln/watxt | strict `:3128`, pod labelled `egress-proxy: "true"` | Enforce removes direct 80/443/FCM; only allowlisted domains work. |
| Prowlarr, Flaresolverr, Opodsync, FreshRSS, Open WebUI, D4TA FL0W | broad `:3129` | Arbitrary URL/feed/model/integration destinations. Open WebUI's llama.cpp traffic is direct via bigpc exception/NO_PROXY. |
| Linkwarden | broad `:3129` + `NODE_USE_ENV_PROXY=1` + `PROXY`/`PROXY_BYPASS` for worker | Not labelled `egress-proxy: "true"`; monolith archiver intentionally direct; `allow-linkwarden-egress-proxy` allows proxy, direct stays fallback. |
| Home Assistant | main broad `:3129`; init container strict `egress-proxy-env` via `envFrom` | No pod label; enforce excludes direct internet by `app.kubernetes.io/name: home-assistant`; `allow-homeassistant-egress-proxy`. |
| OpenCanary | none | Own strict egress policy; excluded from baseline policies. |
| qBittorrent, Syncthing | none | qBittorrent uses its WireGuard sidecar + arbitrary public ports; Syncthing is hostNetwork (AR-18). |

### `scripts/egress-report.sh`

`bash scripts/egress-report.sh [since]` (default `24h`, passed to
`kubectl logs --since`) requires `kubectl` and `jq`. It maps current pod IPs
from `kubectl -n apps get pods` to names, reads
`kubectl -n base logs deploy/egress-proxy --since=<SINCE>`, parses Squid's
log with awk (field 3 client IPv4, field 6 method, field 7 URL; strips
`:port`, scheme/path/port), counts `(ip, host)`, joins current pods, and prints
`pod<TAB>domain<TAB>count` sorted by pod then descending count.

Only current `apps` pods are mapped (`apps-privileged`/`platform`/`base`
clients and old pod IPs are omitted), and only Squid traffic appears. A
403/`TCP_DENIED` means the ACL/port rule blocked it; add the missing strict
domain to `network/egress-proxy.yaml`, deploy `srv0`, and retest.

## 7. End-to-end traces

- **Pod A → Pod B (`apps`):** A resolves B via kube-dns (DNS policy),
  connects to B's Service ClusterIP → backend pod IP. A's egress allows
  same-namespace/`apps-privileged`; B's `deny-all-ingress` still blocks it until
  B has an explicit destination ingress policy admitting A (e.g. Immich DB/
  Valkey/ML, Jellyfin from arr-stack/Seerr, qBittorrent from arr-stack).
- **Pod → internet:** labelled apps use the proxy (`egress-proxy-env` or broad
  ConfigMap): `allow-egress-proxy` (source apps → base Squid pod 3128/3129) and
  `base/allow-apps-egress-proxy` (destination) both allow; Squid checks
  ports/ACLs/telemetry and relays. Unlabelled/log-only apps use direct 80/443/
  FCM via `allow-internet-egress` minus private ranges; in `enforce` labelled
  pods and Home Assistant cannot use direct internet. Other ports need a narrow
  exception (e.g. qBittorrent).
- **External → Traefik → app:** public goes vps0 → tunnel → srv0 hostPort 8443
  (hub only; source `10.99.0.1`), LAN/VPN direct on 80/443. HostPort DNAT
  preserves source; edge `allow-traefik-ingress` accepts hub/LAN/VPN on the
  documented ports; app namespace policy admits only edge Traefik. `private-access`
  enforces LAN/VPN for private routes; direct LAN→pod is blocked without an
  app-specific allow (e.g. Jellyfin readiness).
- **No direct pod → LAN:** `allow-internet-egress` excludes RFC1918, and no
  general app→LAN rule exists. Only explicit exceptions (Home Assistant all
  LAN, Frigate RTSP, D4TA FL0W ADB/agents, Open WebUI bigpc:8080) pass; hostNetwork
  workloads are governed by host firewall/routing instead.

## 8. Troubleshooting and sharp edges

This cluster uses Flannel + standard NetworkPolicies, **not Cilium** (no
`cilium` CLI/Hubble/CiliumNetworkPolicy). Policy drops are not individually
logged by default; verify with object inspection and pod probes.

### Read-only inspection

```bash
kubectl get networkpolicy -A
kubectl -n apps describe networkpolicy allow-internet-egress
kubectl get pods -A -o wide
kubectl -n apps get pods --show-labels | grep -E 'egress-proxy|app='
kubectl -n base get deploy,pod,svc,ep egress-proxy
kubectl -n apps get configmap egress-proxy-env -o yaml
kubectl -n apps get configmap egress-proxy-broad-env -o yaml
kubectl -n base logs deploy/egress-proxy --tail=100
kubectl -n base exec deploy/egress-proxy -- cat /etc/squid/squid.conf
bash scripts/egress-report.sh 24h

# Host firewall/listeners on srv0 (read-only)
sudo firewall-cmd --list-all
sudo firewall-cmd --zone=trusted --list-all
sudo firewall-cmd --list-policies
sudo firewall-cmd --policy=lan-to-pods --list-all
sudo ss -ltnup | grep -E ':(80|443|8443|6443|3128|3129)\b'
sudo iptables -t nat -S | grep -E '80|443|8443'   # hostPort DNAT
sudo iptables -S | grep -iE 'kube|netpol|forward'
sudo wg show                                       # tunnel + flannel WireGuard
```

### Pod connectivity probes

Use an existing pod with `curl`/`nc`/`wget`/`sh`; avoid debug pods unless
necessary (a new pod is a new object, may lack labels, and needs cleanup). Use
short timeouts; probes create logs and may hit external services.


```bash
kubectl -n apps exec -it deploy/nextcloud -c postgresql -- sh -c 'pg_isready -U nextcloud'
kubectl -n apps exec -it deploy/<APP> -- sh -c 'curl -sS -m 5 -o /dev/null -w "%{http_code}\n" --noproxy "*" https://example.com/'
kubectl -n apps exec -it deploy/<APP> -- sh -c 'curl -sS -m 5 -o /dev/null -w "%{http_code}\n" https://example.com/'
kubectl -n apps exec -it deploy/<APP> -- sh -c 'curl -sS -m 5 -o /dev/null -w "%{http_code}\n" --noproxy "*" http://<ROUTER_LAN_IP>/'
kubectl -n apps exec -it deploy/<APP> -- getent hosts egress-proxy.base.svc.cluster.local
```

From LAN/VPN or srv0 host, test Traefik:
`curl -sk -o /dev/null -w '%{http_code}\n' https://<APP>.<SERVICES_DOMAIN>/`.

### Common failure modes

| Symptom | Likely cause / check |
|---|---|
| Pod A cannot reach a same-namespace Service | Destination ingress only allows Traefik unless explicit for A; check policy, labels, AND/OR placement. |
| App cannot reach `ntfy.base:3000` | Egress allows it, but ntfy's ingress lists specific publishers (see caveats). |
| App cannot reach a LAN host | Expected: internet allow excludes RFC1918/CGNAT/link-local. Add a narrow reviewed exception. |
| LAN client cannot open an app URL | Must hit Traefik 80/443; check `lan-to-pods`, edge `<LAN_CIDR>`, route exposure/`private-access`, `allow-traefik-ingress`. |
| Public `home.*` fails at policy | Check hub `10.99.0.1/32` on 80/8443, PROXY trust, tunnel path. 8443 is intentionally not LAN/VPN-open. |
| VPN client fails to reach srv0 apps | Check VPN `RETURN` preserves `10.100.0.x`, firewalld trusts `10.100.0.0/24`, edge allows 80/443, `private-access` has VPN. |
| App has no internet after `enforce` | Labelled pod lost direct egress but ignores proxy env/config. Fix app proxy env/`NODE_USE_ENV_PROXY=1` or listener. |
| Proxied request denied | Strict domain missing from ACL, telemetry deny, port check, or base egress port missing. Check Squid logs; add ACL and deploy `srv0`. Squid allows `:8443` CONNECT but base egress allows outbound 80/443/5228/5229/5230 only. |
| Internal calls break after proxy rollout | NO_PROXY missing host/CIDR (Node ignores CIDRs); public `*.<SERVICES_DOMAIN>` is intentionally proxied. Restart pods after ConfigMap changes. |
| Strict URL fails, broad works | App fetches arbitrary URLs and belongs on `:3129`, or strict ACL group lacks a domain. |
| DNS/pod-to-pod breaks cluster-wide | Pod/service CIDRs removed from firewalld `trusted`, or `lan-to-pods` broken (previously tried/reverted). |
| HostNetwork app differs | HostNetwork bypasses CNI policies; use host firewall and explicit `ipBlock` (e.g. `10.42.0.1`). |
| `egress-report.sh` misses an app | It maps only current `apps` pods from Squid logs; other namespaces/IPs/direct traffic are omitted. |

### Things that break traffic if changed accidentally

- Removing `10.42.0.0/16`, `10.43.0.0/16`, or `10.100.0.0/24` from firewalld `trusted` or removing `lan-to-pods`.
- Changing/removing K3s/flannel ports in `k3s-node-prep.sh`; removing the `9100` drop exposes unauthenticated node-exporter.
- Restoring broad `10.42/10.43` app egress, removing proxy ingress/`allow-egress-proxy`, or switching to `enforce` without ACLs/testing.
- Renaming/moving namespaces (`platform.network.namespaces.platform`, `platform.network.namespaces.appsPrivileged`, app namespaces) without updating policies/PVCs/PVs.
- Changing `platform.network.lanCidr`/`platform.hosts.bigpc` without updating policies, `private-access`, NFS, HA/Frigate, llama-cpp EndpointSlice, and NO_PROXY. (Firewalld rules use fixed pod/service/VPN CIDRs, not these values.)
- Removing default-deny policies; adding `hostNetwork: true` to a normal app; removing apiserver `10.43.0.1/32`+`<LAN_CIDR>:6443` or kube-dns ingress.
- Labelling an app `egress-proxy: "true"` while it ignores proxy env, or putting arbitrary-URL apps on `:3128` instead of `:3129`.
- Treating Traefik as hostNetwork or replacing hostPort DNAT with ServiceLB/NodePort (breaks source preservation and edge policy scope).

### Known edge cases and items to verify live

- **HostPort services on LAN:** Mosquitto hostPorts (`8883/9001`) are documented
  for LAN clients, but baseline ingress allows only Traefik pods and
  Mosquitto's own ingress adds only same-namespace HA/Frigate pods; OpenCanary
  has bare hostPorts and no LAN ipBlock. Verify live reachability if relying on
  direct LAN access.
- **Proxy `:8443` vs base egress:** Squid allows `CONNECT :8443`, but
  `network/egress-base.yaml` allows outbound TCP 80/443/5228/5229/5230 only.
- **Readiness/wording:** egress-proxy readiness probes TCP `3128` only (a
  broken `:3129` would not fail it).

## 9. Where the moving parts live

| Concern | File |
|---|---|
| Namespace creation + PSA labels | `targets/srv0/chart/templates/base/cluster/namespaces.yaml` |
| Namespace baseline ingress + edge Traefik/hub/VPN/LAN allows | `targets/srv0/chart/templates/base/network/ingress-*.yaml` |
| Base + platform egress baselines | `targets/srv0/chart/templates/base/network/egress-{base,platform}.yaml` |
| Apps egress baseline + exceptions + proxy allow | `targets/srv0/chart/templates/base/network/egress-apps.yaml` |
| Apps-privileged egress baseline + exceptions | `targets/srv0/chart/templates/base/network/egress-apps-privileged.yaml` |
| Squid deployment/ConfigMap/Service/ACLs/ingress policy | `targets/srv0/chart/templates/base/network/egress-proxy.yaml` |
| Shared proxy URLs/NO_PROXY/env helpers | `targets/srv0/chart/templates/_proxy.tpl` |
| Proxy ConfigMaps (`apps` + `apps-privileged`) | `targets/srv0/chart/templates/base/network/egress-proxy-env.yaml` |
| `platform.network.egressProxyMode` default | `targets/srv0/config_template/values.yaml` |
| Strict/broad/direct client wiring, labels | per-app files under `targets/srv0/chart/templates/apps/` (including `immich/`, `arr-stack.yaml`, `fmd.yaml`, `fmd-stats.yaml`, `freshrss.yaml`, `opodsync.yaml`) |
| D4TA proxy helpers, module policies, blocker hostNetwork | `targets/srv0/chart/charts/d4ta-0.1.9.tgz` (`d4ta/templates/{_helpers.tpl,d4ta-networkpolicies.yaml,d4ta-blocker.yaml,d4ta-flow.yaml,d4ta-home.yaml,d4ta-tags.yaml}`) |
| Per-component destination ingress | `targets/srv0/chart/templates/base/services/ntfy.yaml`, `security/{authelia/,crowdsec*.yaml,falco.yaml,cert-manager.yaml}`, `network/monitoring-network-policies.yaml`, `observability/infra-health-exporter.yaml`, `storage/nfs-server.yaml`, and app templates |
| Traefik hostPorts/no Service/PROXY trust | `targets/srv0/chart/templates/base/network/traefik.yaml` |
| VPN hostNetwork server/DNS + NAT/firewall rules | `targets/srv0/chart/templates/base/services/vpn.yaml`, `targets/srv0/chart/files/ra-amneziawg-start.sh` |
| Firewall ports/zones, `lan-to-pods`, sysctls; flannel backend/K3s config | `scripts/k3s-node-prep.sh`, `targets/srv0/k3s/server-config-common.yaml` |
| Egress report script | `scripts/egress-report.sh` |
| Edge routes/host inventory/private-access | `targets/srv0/chart/values.yaml`, `targets/srv0/chart/templates/edge/{edge-routes,edge-middlewares}.yaml` |
| Design docs | `docs/reference/platform.md#networkpolicy-model`, `docs/reference/security.md`, `docs/reference/operations.md#egress-proxy`, `docs/reference/apps.md`, `docs/deep-dives/edge-and-auth.md`, `docs/deep-dives/remote-access-vpn.md`, `docs/deep-dives/public-exposure-tunnel.md` |
