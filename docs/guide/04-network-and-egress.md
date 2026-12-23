# Network and egress

**Goal of this chapter:** understand how packets reach pods and how outbound
traffic is constrained. **Time:** about 6 minutes.

## Traffic must pass every layer

Traffic is allowed only if every gate agrees:

1. the `srv0` host firewall passes the packet;
2. the source namespace's egress policy allows the destination;
3. the destination namespace's ingress policy allows the source.

For internet access, an opted-in app is also forced through the Squid egress
proxy on `base/egress-proxy` (`:3128` allowlist or `:3129` arbitrary URLs).

```text
Internet / LAN / VPN / public tunnel
             │
             ▼
 srv0 firewall + hostPorts (80/443/8443)
             │
             ▼
     edge Traefik  ──►  app/base/platform Services
                         (ingress policies decide who may connect)
                              │
                              ├─ direct internet (unlabelled)
                              └─ Squid :3128 / :3129 (labelled)
```

Tunnel NAT, VPN host rules, and Traefik routes are explained in later chapters;
this chapter covers the Kubernetes and host packet gates.

## Host and CNI plumbing

- Pod CIDR is `10.42.0.0/16`; Service CIDR is `10.43.0.0/16` (K3s defaults).
  kube-dns resolves Service names; Service IPs DNAT to pods. Flannel
  `wireguard-native` is the CNI; there is no Cilium/eBPF policy engine, only
  standard Kubernetes NetworkPolicies enforced by K3s.
- `hostPort` keeps the pod in its own network namespace and installs host-side
  DNAT preserving the real client source (Traefik 80/443/8443, Mosquitto,
  OpenCanary). `hostNetwork` shares the node network and bypasses CNI policies:
  Syncthing (AR-18), D4TA blocker, remote-access VPN/DNS, and the NFS CSI node
  plugin. Traefik and OpenCanary are **not** hostNetwork.
- The host firewall trusts pod/service CIDRs and the VPN CIDR so CNI forwarding
  works; LAN/VPN clients reach Traefik hostPorts. Kubelet metrics `9100` stay
  dropped from the LAN and are scraped from the pod network.

## Ingress: default deny, explicit allows

Every workload namespace has a `deny-all-ingress` baseline plus explicit
`allow-traefik-ingress` and per-app policies. `system-upgrade` has no policies.
App-specific destination ingress policies live with the app template: being
reachable from Traefik does not make an app reachable from another app.

Key boundaries:

- `edge` Traefik is allowed into app/base/platform Services; app namespaces
  allow only Traefik (plus specific in-cluster callers).
- `base/ntfy` explicitly allows the internal publishers (Grafana, Vector, D4TA
  home, Renovate, CrowdSec LAPI, VPN notifier); a selector without a namespace
  selector only matches the policy's own namespace.
- Platform services (Prometheus/Loki, KSM, node-exporter, Fluent Bit, Falco
  metrics, VPN DNS) have narrow source selectors.
- HostNetwork apps and OpenCanary are outside CNI policy and rely on host
  firewall/explicit rules.

Full namespace/policy tables: [Network reference](../reference/network.md).

## Egress: baseline plus exceptions

`base`, `apps`, `apps-privileged`, and `platform` default-deny egress and add
only named allows.

- **`base`:** DNS, same-namespace, internet 80/443, and apiserver; no general
  base→LAN or base→app traffic. The narrow Prometheus scrape policy
  (`egress-prometheus.yaml`) is the only exception for kubelet/exporter
  metrics; health probes belong to the `platform` policy.
- **`apps` / `apps-privileged`:** DNS, same-namespace, public internet (direct
  or proxy), apiserver, and `base/ntfy`; app-to-app acceptance is decided by
  the destination ingress policy. Do **not** restore broad `10.42/10.43` egress.
- **`platform`:** the monitoring/infrastructure paths needed by NFS, DNS,
  CrowdSec, Fluent Bit, Vector, and health probes.
- Exceptions are explicit and narrow: hostNetwork Syncthing, OpenCanary,
  Linkwarden's monolith fallback, D4TA blocker/agents, and similar entries each
  have their own policy. See the table in the reference.

## The Squid egress proxy

`base/egress-proxy` is an explicit HTTP(S) forward proxy with two listeners:

| Listener | Use |
|---|---|
| `:3128` | Strict allowlist: only domains in the named ACL groups |
| `:3129` | Broad listener for apps fetching arbitrary user URLs; telemetry blocked |

Pods labelled `egress-proxy: "true"` lose direct 80/443 egress and must use the
proxy environment variables; unlabelled pods stay direct. Proxy env ConfigMaps
are rendered by the `srv0` chart (`egress-proxy-env` for strict,
`egress-proxy-broad-env` for broad) into `apps` and `apps-privileged`; pods
consume them with `envFrom` or ConfigMap key references.

Client modes:

- **Strict** — the app uses `:3128`; only allowlisted domains work. Used by
  apps that fetch known metadata (Immich, D4TA `home`/`dscpln`/`watxt`, etc.).
- **Broad** — the app uses `:3129` because users supply arbitrary URLs (browser
  tools, D4TA FL0W).
- **Direct** — the app is unlabelled and keeps direct egress. Used only where
  the client ignores proxy env vars or is reviewed as safe (D4TA TAG5, D4TA
  blocker, some hostNetwork/root services).

`NO_PROXY` must include in-cluster Services, pod/service CIDRs, LAN/VPN and the
public tunnel IP so internal traffic does not loop through Squid. Its list is
defined in `egress-proxy-env.yaml`; `validate.sh` checks that every app Service
is covered. Node's `EnvHttpProxyAgent` ignores CIDR entries, so Node clients
that call a literal internal IP need that IP listed explicitly (for example
`10.42.0.1` for the D4TA blocker). DNS filtering is **not** part of this proxy.

`bash scripts/egress-report.sh [since]` reads Squid logs and maps client pod
IPs to app pods in both `apps` and `apps-privileged`, reporting
`pod, domain, count`. Use it before moving an app from direct to strict/broad.

## Traces and troubleshooting

- **Public app fails at Traefik:** check the `edge` and app-namespace ingress
  policies, Traefik PROXY trust, and route placement.
- **App-to-app call fails:** check both source egress (does the namespace allow
  that destination?) and destination ingress (is there an allow for that
  source?). Often the egress is open but the destination has no allow.
- **Internet call fails through the proxy:** check proxy env injection,
  `NO_PROXY`, the matching ACL group, and readiness (`:3128` only checks that
  listener, not `:3129`).
- **HostNetwork app differs:** CNI policies do not apply; use host firewall and
  explicit `ipBlock` rules.
- **Known edge cases in the current source:** verify live reachability before
  relying on direct LAN hostPorts (Mosquitto/OpenCanary) and note that Squid's
  `CONNECT :8443` allowance may exceed base egress's port allowlist.

### Why it is built this way

- **Ingress owns app-to-app access:** one default-deny egress baseline per
  namespace plus destination ingress allows keeps the policy set small and
  avoids a per-app egress matrix.
- **Two-tier opt-in proxy:** a strict allowlist and a broad arbitrary-URL
  listener cover both needs without transparent interception, per-pod iptables,
  or a CNI migration. Direct exceptions are documented and weaker. See
  [decision 0008](../decisions/0008-default-deny-egress-and-opt-in-proxy.md).

---

**Previous:** [Storage and backups](03-storage-and-backups.md) · **Next:** [Tunnels and remote access](05-tunnels-and-remote-access.md)
