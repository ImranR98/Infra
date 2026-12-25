# Network reference

Contracts and lookup details for NetworkPolicies, egress, and the Squid proxy.
For the walkthrough, read [Network and egress](../guide/04-network-and-egress.md).

## Host and CNI

- Pod CIDR `10.42.0.0/16`; Service CIDR `10.43.0.0/16` (K3s defaults). Flannel
  `wireguard-native` is the CNI; standard Kubernetes NetworkPolicies are
  enforced by K3s.
- `hostPort` pods stay in their pod network namespace; host-side DNAT preserves
  real client source (Traefik, Mosquitto, OpenCanary).
- `hostNetwork` pods share the node namespace and bypass CNI policies:
  Syncthing (AR-18), D4TA blocker, remote-access VPN/DNS, NFS CSI node plugin.
- Host firewall trusts pod/service CIDRs and the VPN CIDR; kubelet metrics
  `:9100` are dropped from the LAN and scraped from the pod network.

## Namespace ingress and egress

| Namespace | Ingress baseline | Egress baseline |
|---|---|---|
| `base` | default deny + Traefik/per-service allows | DNS, same-namespace, apiserver, internet 80/443; narrow Prometheus scrape egress; no general base→LAN/app |
| `apps` | default deny + Traefik + per-app destination allows | DNS, same-namespace, public internet (direct/proxy), apiserver, `base/ntfy`; destination ingress decides app-to-app |
| `apps-privileged` | same as `apps` | same as `apps`, with explicit destination ingress for privileged apps |
| `platform` | default deny + narrow infrastructure allows | NFS, DNS, apiserver, Loki log push, health probes, CrowdSec, ntfy, etc. |
| `edge` | default deny + Traefik/ACME ingress | Traefik egress to app Services, DNS, CrowdSec LAPI/AppSec, metrics |
| `system-upgrade` | no policies | no policies |

Policies live in `targets/srv0/chart/templates/base/network/` (one file per
namespace/concern); app-specific destination policies live in app templates.
Baseline files: `ingress-workloads.yaml`, `ingress-edge.yaml`,
`ingress-kube-system.yaml`, `egress-{base,prometheus,apps,apps-privileged,platform}.yaml`,
`monitoring-network-policies.yaml`, and service/app templates.
`egress-apps-baseline.yaml` holds the shared egress baseline for both app
namespaces; `egress-apps.yaml` and `egress-apps-privileged.yaml` add only
namespace-specific exceptions.

Notable destination ingress allows (examples; source is authoritative):

- `base/ntfy`: Alertmanager, Vector (platform), D4TA home, Grafana, Renovate,
  and the remote-access notifier.
- Monitoring: Prometheus/Loki from `base`/`platform`; Prometheus (base)
  scrapes KSM/node-exporter/Falco/`infra-health-exporter` in `platform`, D4TA
  FL0W in `apps-privileged`, CoreDNS in `kube-system`, and kubelet on the node
  LAN address; Alloy logs (platform) pushes pod logs to Loki; Alertmanager
  (base) posts alert webhooks to ntfy.
- D4TA/module and app-to-app rules stay with their templates (e.g. D4TA
  home/dscpln/watxt/flow policies, Immich, Nextcloud/Linkwarden databases).
- HostNetwork exceptions rely on host firewall/explicit `ipBlock`: Syncthing
  LAN discovery, D4TA blocker on `10.42.0.1:8794`, OpenCanary hostPorts.

## Egress proxy

`targets/srv0/chart/templates/base/network/egress-proxy.yaml` runs Squid in
`base`:

- `:3128` strict allowlist (`egress-proxy-env` ConfigMap);
- `:3129` broad arbitrary-URL listener (`egress-proxy-broad-env` ConfigMap);
- both deny telemetry domains; readiness checks only TCP `:3128`;
- labelled pods lose direct internet egress and must use the proxy; unlabelled
  pods keep direct egress.

`egress-proxy-env.yaml` renders the two ConfigMaps into `apps` and
`apps-privileged`; D4TA's dependency chart consumes them (the srv0 chart creates
them). Strict ACL groups in `egress-proxy.yaml`:

| ACL group | Purpose / examples |
|---|---|
| `common_dst` | GitHub, the homelab domain, shared metadata |
| `frigate_dst`, `jellyfin_dst`, `navidrome_dst`, `nextcloud_dst`, `radarr_dst`, `sonarr_dst`, `seerr_dst`, `tvtrack_dst`, `immich_dst`, `fmd_dst`, `fmdstats_dst`, `headlamp_dst`, `homeassistant_alerts_dst`, `d4ta_dst` | Per-app allowlists for known services and metadata/push domains |

Add missing domains to the matching ACL in `egress-proxy.yaml`, not by bypassing
the proxy. Telemetry is blocked on both listeners. `NO_PROXY` is defined in
`egress-proxy-env.yaml`: loopbacks, cluster/pod/service CIDRs, LAN, VPN, public
tunnel IP, and selected in-cluster service names. Add entries there, then
restart `envFrom` pods (native) or redeploy chart apps. DNS filtering is not
part of this proxy.

Client wiring: labels `egress-proxy: "true"` opt into proxying; pods consume
the proxy ConfigMaps with `envFrom` or ConfigMap key references. Strict clients
use `:3128`; broad clients use `:3129`; direct clients (unlabelled) keep direct
egress. Current examples: D4TA `home`/`dscpln`/`watxt` strict, `flow` broad,
`tags` direct; tvtrack strict with `NODE_USE_ENV_PROXY=1`. The authoritative
per-app choice is in each app/template's values.

Inspection: `bash scripts/egress-report.sh 24h` maps Squid client IPs to pods in
`apps` and `apps-privileged` and prints `pod, domain, count`. Logs:
`kubectl -n base logs deploy/egress-proxy --tail=100`.

## Sharp edges

- Removing default-deny policies, adding `hostNetwork: true` to a normal app,
  or wide pod-CIDR egress breaks the containment model.
- A destination ingress allow is required for app-to-app traffic even when the
  source namespace's egress baseline allows internet.
- hostPort keeps a pod in its pod network namespace (CNI policies still apply);
  only hostNetwork bypasses CNI policies.
- Squid readiness does not test `:3129`; verify broad proxying separately.
- Direct LAN/Mosquitto/OpenCanary hostPort reachability and the `:8443` proxy vs
  base egress port allowlist are known items to verify live before relying on
  them.
- Full inspection commands: [Inspect and troubleshoot](../how-to/inspect-and-troubleshoot.md).
