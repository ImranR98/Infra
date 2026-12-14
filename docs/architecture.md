# Architecture

The documented targets run two orchestrators and one public edge. `srv0` runs the
Kubernetes workloads; `vps0` is the public entry point; `bigpc`, `pc`, `deck`, and
`rpi` are Compose satellites.

## Targets

| Target | Role | Orchestrator |
|---|---|---|
| `srv0` | Main server: K3s cluster, shared storage, observability and most long-lived apps | K3s + Compose sidecar for the public-exposure client |
| `vps0` | Public VPS: edge, public apps and the public-exposure hub | Compose |
| `bigpc` | Gaming PC: local model inference via llama.cpp | Compose |
| `pc` | Developer laptop: Syncthing | Compose |
| `deck` | Steam Deck: Syncthing | Compose |
| `rpi` | Raspberry Pi 400: camera stream feeding the NVR | Compose |

![Architecture overview](../architecture.svg)

The table and diagram show the documented targets. Other Kubernetes nodes may exist
but are not shown; see [Platform: multi-node](platform.md#multi-node). Apps are
examples, not an inventory; see [Apps](apps.md).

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
`edge-tls` certificate and its own auth/IPS policy. Private hosts stay off the
public listener through route placement plus `private-access`, and `srv0` stays
functional if the public edge changes.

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
- **Backup/archive jobs** run on a schedule in `apps` and write snapshots under
  `state_backups/`.
- **Syncthing** on `srv0`, `pc`, `bigpc`, and `deck` replicates selected data.
- **NFS** on `srv0` backs the `nfs-apps` StorageClass for shared app state.

## Design goals

- Declarative IaC with minimal custom scripts.
- Security in depth: public-edge auth/IPS, NetworkPolicies, least privilege, and
  hardware grants through the device plugin.
- One public edge, one private origin, and out-of-band access that does not depend on
  K3s being healthy.
- Automated updates (Renovate) and automated, restore-tested backups.

See [Decisions](decisions.md) for the tradeoffs behind these choices.
