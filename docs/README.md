# Architecture and docs map

This is the starting page for the documentation. It gives the system overview,
request paths, and a map of the deep dives and reference pages.

The documented targets run two orchestrators and one public edge. `srv0` and
`vps0` are the required pair (Kubernetes workloads and public entry point);
`bigpc`, `pc`, `deck`, and `rpi` are optional Compose satellites.

## Docs map

The detailed plain-English walkthroughs live in the deep dives:

- [Public-exposure tunnel](deep-dives/public-exposure-tunnel.md) — vps0 ↔ srv0 WireGuard path, NAT rules, reliability.
- [Remote-access VPN](deep-dives/remote-access-vpn.md) — AmneziaWG server, client profiles, DNS, host-netns rules.
- [Edge routing and authentication](deep-dives/edge-and-auth.md) — both Traefik edges, `EDGE_ROUTES`, TLS/ACME, Authelia, CrowdSec, geoblock.
- [Network policies and egress](deep-dives/network-policies-and-egress.md) — CNI/host firewalls, NetworkPolicies, Squid egress proxy.
- [Storage and backups](deep-dives/storage-and-backups.md) — NFS/PVs/PVCs, ownership, snapshots, restore.
- [Deploy and config flow](deep-dives/deploy-and-config-flow.md) — config/secrets layout, validation, Helm/Compose deploy, Renovate.
- [Observability and alerting](deep-dives/observability-and-alerting.md) — metrics, logs, Grafana alerts, ntfy, logtfy, Falco.

Reference pages: [Platform](reference/platform.md) for platform contracts and tables,
[Operations](reference/operations.md) for runbook commands, [Apps](reference/apps.md) for app
special cases, and [Security](reference/security.md) for accepted risks and reviewed
controls. Architecture decisions are recorded under [decisions/](decisions/README.md).

## Targets

| Target | Role | Orchestrator |
|---|---|---|
| `srv0` | Main server: K3s cluster, shared storage, observability and most long-lived apps | K3s + Compose sidecar for the public-exposure client |
| `vps0` | Public VPS: edge, public apps and the public-exposure hub | Compose |
| `bigpc` | Gaming PC: local model inference via llama.cpp (ROCm) and the D4TA archive agent | Compose |
| `pc` | Developer laptop: Syncthing and local llama.cpp (Intel SYCL) | Compose |
| `deck` | Steam Deck: Syncthing | Compose |
| `rpi` | Raspberry Pi 400: camera stream feeding the NVR | Compose |

![Architecture overview](../architecture.svg)

Other Kubernetes nodes may exist but are not shown; see
[Platform: multi-node](reference/platform.md#multi-node). Apps are examples, not an
inventory; see [Apps](reference/apps.md).

## Request paths

### Public HTTP(S)

```text
Internet
  → vps0 Traefik :443
      · vps0 apps: TLS + Authelia/CrowdSec/geoblock
      · home.* traffic: TLS passthrough (TCP) to 10.99.0.2:8443
  → public-exposure WireGuard (vps0 10.99.0.1 ↔ srv0 10.99.0.2)
  → srv0 Traefik websecure-proxy :8443
      · terminates edge-tls
      · geoblock + CrowdSec + Authelia, then the edge IngressRoute
  → app Service
```

`vps0` owns the public IP and the per-host Let's Encrypt certificates for its own
apps. The `home.<SERVICES_DOMAIN>` tree is passed through to `srv0`, which owns the
`edge-tls` certificate and its own auth/IPS policy. Private hosts stay off the public
listener through route placement plus `private-access`, and `srv0` stays functional
if the public edge changes.

### LAN and VPN

```text
client → remote-access AmneziaWG (10.100.0.0/24)
       → srv0 Traefik :443 (edge-tls + private-access for private routes)
       → app Service
```

The remote-access DNS pod answers `*.<SERVICES_DOMAIN>` with `10.100.0.1`, so normal
service URLs keep working. Some apps are private-only; the rest are LAN/VPN-reachable
without a forward-auth filter where they provide their own authentication.

### Management paths

- **Renovate** runs as the `renovate-daily` CronJob in `base`; app repos auto-merge
  non-major updates after `test`, Infra PRs are a manual gate.
- **Backups** use Velero + in-cluster RustFS (`backup` namespace, disabled until
  the optional `backup:` config block is filled) with explicit PVC labels and
  Velero schedules. Compose state is pulled by in-cluster backup CronJobs to
  RustFS; off-machine replication of the RustFS data is handled externally.
- **External watchdog** on `vps0`: Prometheus + blackbox-exporter + Alertmanager
  probe srv0 health endpoints and notify through the `ntfy.sh` fallback topic.
- **Syncthing** on `srv0`, `pc`, `bigpc`, and `deck` replicates selected data.
- **NFS** on `srv0` backs the `nfs-apps` StorageClass for shared app state.
- **Secrets** stay in gitignored `config/`; there is no encrypted-secrets-in-Git
  workflow.

## Tunnels and remote access

### Public-exposure tunnel

```text
vps0 hub pubexp-server0 (10.99.0.1)
  ├── srv0 host pubexp-client0 (10.99.0.2)
  ├── torrent client tunnel peer (10.99.0.3)
  └── initramfs preboot client (10.99.0.4)
```

`vps0` is the WireGuard hub: a host-network Compose container that owns
`pubexp-server0` and its port-DNAT/MSS rules. `srv0` connects out as
`pubexp-client0` and receives `home.*` TLS passthrough on `:8443`; the same hub
also relays qBittorrent peer traffic and the remote-access VPN, while remote LUKS
unlock uses the separate initramfs client (`10.99.0.4`), not the srv0 sidecar.
For the end-to-end walkthrough (configs, rules, request path, watchdog), see
[Public-exposure tunnel](deep-dives/public-exposure-tunnel.md).

### Remote-access VPN

```text
client → vps0 :51820/udp
       → public-exposure tunnel
       → srv0 :51830/udp
       → AmneziaWG ra-amneziawg0 (10.100.0.0/24)
```

A host-network pod on `srv0` runs the AmneziaWG server (`ra-amneziawg0`,
`10.100.0.0/24`) with generated client profiles on a PVC; a CoreDNS pod at
`10.100.0.1:53` answers `*.<SERVICES_DOMAIN>` with the VPN address. The full
walkthrough is in [Remote-access VPN](deep-dives/remote-access-vpn.md).

## Design goals

- Declarative IaC with minimal custom scripts.
- Security in depth: public-edge auth/IPS, NetworkPolicies, least privilege, and
  hardware grants through the device plugin.
- One public edge, one private origin, and out-of-band access that does not depend on
  K3s being healthy.
- Automated updates (Renovate) and automated, restore-tested backups.
