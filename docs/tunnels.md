# Tunnels and remote access

Two WireGuard-based paths: a public-exposure tunnel that carries the public `home.*`
tree to `srv0`, and an AmneziaWG remote-access VPN for full-tunnel clients.

## Public-exposure tunnel

```text
vps0 hub pubexp-server0 (10.99.0.1)
  ├── srv0 host pubexp-client0 (10.99.0.2)
  ├── torrent client tunnel peer (10.99.0.3)
  └── initramfs preboot client (10.99.0.4)
```

- `vps0`: `public-exposure-server-wg` is host-network Compose. It creates
  `pubexp-server0`, applies the kernel DNAT mappings, and clamps TCP MSS. All host
  rules are lifecycle-bound to the container.
- `srv0`: `public-exposure-client-wg` is a host-network Compose sidecar. It is
  deliberately outside K3s so it stays up when the cluster is down; that is what
  makes remote LUKS unlock possible.
- `targets/vps0/compose/files/public-exposure/forwards.conf` is the port map:
  preboot SSH `8887 → 10.99.0.4:22`, the torrent client `56881/tcp+udp → 10.99.0.3`, and
  the remote-access VPN `51820/udp → 10.99.0.2:51830`.
- The tunnel MTU is **static at 1280** on both ends. srv0's traffic is
  double-encapsulated: the public-exposure WireGuard runs inside the GL.iNet's
  Mullvad WireGuard, whose interface MTU is 1420 (measured; the router answers
  `Frag needed and DF set (mtu = 1420)`). The public-exposure outer header adds
  60 bytes, so the inner MTU must stay at or below 1360; 1280 leaves 80 bytes of
  margin and also carries the remote-access VPN (`ra-amneziawg0` is MTU 1180).
  Do not raise the static MTU without re-measuring the Mullvad path. Both
  entrypoints clamp TCP MSS.
- `tunnel-watch.sh` runs inside the srv0 client container. It pings the hub over the
  tunnel every minute and, when loss is above 5% for two consecutive checks while the
  hub's outer IP is still reachable, rebinds the WireGuard UDP socket to a fresh source
  port. That forces a new CGNAT mapping: the srv0↔vps0 flow can be pinned to a degraded
  upstream path (15–40% loss, TCP collapsed to ~80 kbps) while another WireGuard peer
  on the same host and ISP stays clean. After three unsuccessful rebinds it backs off
  for 30 minutes. A dead WAN or hub is detected via the outer IP and does not trigger a
  rebind.
- `scripts/public-exposure-keygen.sh` generates the hub/client/torrent/preboot
  keys and both confs. `--force` rotates every client. It writes the vps0 hub conf
  under `config/vps0/public-exposure/` for copying to vps0.
- `scripts/preboot.sh public-exposure` installs the initramfs client so dropbear can
  be reached over the tunnel before the LUKS root is unlocked.

## Remote-access VPN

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
  online. Keep it; it is the VPN connection notification.
- Fetch a client profile on an unlocked host with
  `bash scripts/remote-access-client.sh <client>`.
- Clients must support AmneziaWG; vanilla WireGuard clients cannot use this profile.

## Checks

```bash
# On vps0
wg show pubexp-server0

# On srv0
wg show pubexp-client0
ip -4 addr show ra-amneziawg0
ip route | grep 10.100.0.0/24
docker logs public-exposure-client-wg 2>&1 | grep tunnel-watch | tail
```

For MTU issues, both tunnel interfaces must report `mtu 1280`; the public-exposure
outer packet is 1340 bytes and must fit the GL.iNet's Mullvad MTU (1420). For a
failed public route, verify the vps0 TCP router, the srv0 `websecure-proxy`
listener, and the `edge/edge-tls` certificate in that order.
