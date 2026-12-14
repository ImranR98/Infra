# Architecture

The documented targets run two orchestrators and one public edge. `srv0` runs the
Kubernetes workloads; `vps0` is the public entry point; `bigpc`, `pc`, `deck`, and
`rpi` are Compose satellites.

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
[Platform: multi-node](platform.md#multi-node). Apps are examples, not an
inventory; see [Apps](apps.md).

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
- **Backup/archive jobs** run on a schedule in `apps` and write snapshots under
  `state_backups/`.
- **Syncthing** on `srv0`, `pc`, `bigpc`, and `deck` replicates selected data.
- **NFS** on `srv0` backs the `nfs-apps` StorageClass for shared app state.

## Tunnels and remote access

### Public-exposure tunnel

```text
vps0 hub pubexp-server0 (10.99.0.1)
  ├── srv0 host pubexp-client0 (10.99.0.2)
  ├── torrent client tunnel peer (10.99.0.3)
  └── initramfs preboot client (10.99.0.4)
```

For an end-to-end walkthrough of the configs, routing, NAT rules, and request
path, see [Public-exposure tunnel](public-exposure-tunnel.md).

- `vps0`: `public-exposure-server-wg` is host-network Compose. It creates
  `pubexp-server0`, applies the kernel DNAT mappings, and clamps TCP MSS. All host
  rules are lifecycle-bound to the container.
- `srv0`: `public-exposure-client-wg` is a host-network Compose sidecar that owns
  the host tunnel interface and firewall rules, independent of the K3s cluster
  lifecycle. Remote LUKS unlock uses the separate initramfs client
  (`10.99.0.4`), not this sidecar.
- `targets/vps0/compose/files/public-exposure/forwards.conf` is the port map:
  preboot SSH `8887 → 10.99.0.4:22`, the torrent client `56881/tcp+udp → 10.99.0.3`, and
  the remote-access VPN `51820/udp → 10.99.0.2:51830`.
- The tunnel MTU is **static at 1280** on both ends. The public-exposure outer
  header adds roughly 60 bytes over IPv4, and srv0's upstream path may add its
  own encapsulation overhead, so the inner MTU must stay well below the path
  MTU. 1280 leaves margin and also carries the remote-access VPN
  (`ra-amneziawg0` is MTU 1180). Do not raise it without re-measuring. Both
  entrypoints clamp TCP MSS.
- `tunnel-watch.sh` runs inside the srv0 client container. It pings the hub over the
  tunnel every minute and, when loss is above 5% for two consecutive checks while the
  hub's outer IP is still reachable, rebinds the WireGuard UDP socket to a fresh source
  port. After three unsuccessful rebinds it backs off for 30 minutes. A dead WAN or hub
  is detected via the outer IP and does not trigger a rebind.
- `scripts/public-exposure-keygen.sh` generates the hub/client/torrent/preboot
  keys and both confs. `--force` rotates every client. `scripts/preboot.sh
  public-exposure` installs the initramfs client for remote LUKS unlock.

### Remote-access VPN

```text
client → vps0 :51820/udp
       → public-exposure tunnel
       → srv0 :51830/udp
       → AmneziaWG ra-amneziawg0 (10.100.0.0/24)
```

- `targets/srv0/k3s-base/templates/vpn.yaml` runs the AmneziaWG server as a
  host-network pod. The keygen init container creates the server/client profiles on
  `remote-access-amneziawg-pvc`; client names come from
  `REMOTE_ACCESS_AMNEZIAWG_CLIENTS`.
- Full-tunnel client traffic is masqueraded; cluster-destined traffic keeps the real
  client source so NetworkPolicies and the edge see it.
- `remote-access-dns` binds `10.100.0.1:53` only. It answers
  `*.<SERVICES_DOMAIN>` with the VPN address and forwards everything else to the
  host resolver.
- `conn-notify` watches the userspace UAPI socket and posts to ntfy when a peer comes
  online. Keep it.
- Fetch a client profile on an unlocked host with
  `bash scripts/remote-access-client.sh <client>`. Clients must support AmneziaWG.

## Design goals

- Declarative IaC with minimal custom scripts.
- Security in depth: public-edge auth/IPS, NetworkPolicies, least privilege, and
  hardware grants through the device plugin.
- One public edge, one private origin, and out-of-band access that does not depend on
  K3s being healthy.
- Automated updates (Renovate) and automated, restore-tested backups.
