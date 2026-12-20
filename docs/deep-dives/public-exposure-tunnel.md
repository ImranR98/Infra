# Public-exposure tunnel

Back to [docs index](../README.md).

This page explains the WireGuard tunnel that carries `home.<DOMAIN>` requests
from **vps0** to **srv0** (the host peer `10.99.0.2`). The same hub also has
peers for qBittorrent and the initramfs preboot client; those are summarized at
the end, but the focus here is the vps0 ↔ srv0 web path.

## The one-sentence version

The home server can't accept connections from the internet, so it opens a
persistent encrypted WireGuard connection *out* to the public VPS. The VPS
receives public HTTPS requests for the home hostnames and passes the raw TLS
connection through that tunnel to srv0's own Traefik, which still terminates TLS
and applies srv0's security stack.

```text
Internet browser
   │  HTTPS :443 for *.home.example.com
   ▼
vps0 public IP  (Traefik container 172.19.0.7)
   │  TLS passthrough + PROXY protocol
   │  destination: 10.99.0.2:8443
   ▼
vps0 host kernel routing / NAT
   │  SNAT source -> 10.99.0.1
   │  encrypt with WireGuard
   ▼
UDP :51822 over the internet
   ▼
srv0 host (WireGuard interface pubexp-client0)
   │  decrypt -> 10.99.0.1 -> 10.99.0.2:8443
   ▼
srv0 Traefik websecure-proxy :8443
   │  geoblock / CrowdSec / Authelia / route
   ▼
app pod
```

The snippets below use `home.example.com` as a placeholder for
`home.<SERVICES_DOMAIN>` / `home.<BASE_SERVICES_DOMAIN>`.

---

## 1. What WireGuard actually is

WireGuard is a virtual network interface plus encryption: vps0's
`pubexp-server0` is `10.99.0.1/32`, srv0's `pubexp-client0` is `10.99.0.2/32`.
Packets routed into the interface are encrypted into UDP to the peer's public
endpoint; replies decrypt as if arriving on the virtual interface. Routing,
iptables and TCP treat it as a private point-to-point link.

- **Keys:** Curve25519 pairs; each side keeps its private key (`server.key` /
  `client.key` under `config/<TARGET>/public-exposure/`) and configures the
  other's public key. No CA/username/password. `scripts/public-exposure-keygen.sh`
  generates keys/configs; never commit or print them.
- **`AllowedIPs`:** both a route (destinations sent into the tunnel) and a peer
  source-IP allowlist. Server peer `10.99.0.2/32`, client peer `10.99.0.1/32`.
- **Handshake/NAT:** srv0 is the client because it has no stable inbound address;
  it dials `<VPS0_PUBLIC_IP>:51822` from a random outer port. vps0 learns the
  current outer endpoint from authenticated packets, so changing home IP/NAT
  works. `PersistentKeepalive = 25` keeps the NAT mapping alive.
- **MTU 1280 is static:** outer WireGuard/UDP/IPv4 headers add ~60 bytes; srv0's
  upstream path may add more, and the nested remote-access VPN is 1180. Both
  ends add TCP MSS clamping; WireGuard does not fragment oversized inner packets,
  so raising MTU without re-measuring causes stalls. Do not change it casually.

## 2. The two containers

Both sides use the `linuxserver/wireguard` image, but with custom entrypoints,
`network_mode: host`, `NET_ADMIN`, and `restart: always`. Host networking means
the WireGuard interface and iptables rules they create live in the **host's**
network namespace — there is no Docker bridge in front of the tunnel.

### vps0: `public-exposure-server-wg`

Defined in `targets/vps0/compose/compose.edge.yaml`.

On start:

1. `server-entrypoint.sh` runs `apply-forwards.sh down` and `wg-quick down` to
   clean up anything left by a prior crash.
2. `wg-quick up /etc/wireguard/pubexp-server0.conf` creates `pubexp-server0`,
   assigns `10.99.0.1/32`, listens on UDP 51822, and installs routes for the
   peer `/32`s.
3. `apply-forwards.sh up` installs the iptables rules described below.
4. On `SIGTERM`/`SIGINT` it removes all rules and tears the interface down.
   Every host rule is tied to the container's lifecycle.

The healthcheck is simply `wg show pubexp-server0` — it checks that the
interface exists, not that packets are flowing.

### srv0: `public-exposure-client-wg`

Defined in `targets/srv0/compose/compose.yaml`.

It runs as a Docker Compose sidecar **outside K3s** because it owns host-level
network objects (the host tunnel interface and host firewall rules) and its
presence does not depend on the cluster lifecycle. Serving web requests still
needs the in-cluster Traefik to be running.

It has **nothing to do with remote LUKS unlock**. During preboot, the initramfs
runs its own small non-containerized WireGuard client (`pubexp-pre0`, peer
`10.99.0.4`, installed by `scripts/preboot.sh`) before the OS, Docker, or K3s
exist. That preboot peer is separate from this Compose sidecar.

On start, `client-entrypoint.sh`:

1. Cleans stale state.
2. Adds raw iptables rules — in the reference deployment srv0 runs firewalld,
   which is active and drops packets arriving on an interface created at runtime
   (it gets no firewalld zone). The raw iptables rules work around that:
   - accept `INPUT` on `pubexp-client0`
   - accept `FORWARD` in and out of `pubexp-client0`
   - MSS clamp on forwarded and locally originated TCP SYNs going out
     `pubexp-client0`
3. Runs `wg-quick up /etc/wireguard/pubexp-client0.conf`.
4. Starts `tunnel-watch.sh` in the background.
5. On stop, reverses the rules and removes the interface.

Note the asymmetry: srv0's host firewall allows all traffic on `pubexp-client0`
(because of the runtime-interface problem), while **Kubernetes
NetworkPolicies** do the fine-grained admission for pods, and vps0's rules
limit what it sends into the tunnel.

---

## 3. End-to-end: what happens to `https://tv.home.example.com/`

1. **DNS/TLS arrival:** `*.home.example.com` resolves to vps0's public IP.
   Docker publishes vps0 80/443 to Traefik pinned at `172.19.0.7` on the
   `traefik` network. Traefik's `websecure` entrypoint matches a TCP router
   `HostSNI(home.*) || HostSNI(*.home.*)` with `tls.passthrough: true` — vps0
   does not decrypt, manage certs, or run HTTP middlewares for `home.*`.
2. **vps0 → tunnel:** Traefik forwards to `10.99.0.2:8443` through
   `public-exposure-proxy` (PROXY v2 with the browser's real IP/port). Host
   routing/NAT SNATs the source to `10.99.0.1`, routes into `pubexp-server0`,
   and WireGuard encrypts it to srv0. DNAT/FORWARD/firewall details live in
   `apply-forwards.sh` (section 4); the hub also DNATs remote-access VPN and
   qBittorrent peer flows listed there.
3. **srv0 delivery:** `pubexp-client0` decrypts; host raw iptables rules accept
   input/forward on the runtime interface and clamp MSS. CNI hostPort DNAT maps
   `:8443` to the edge Traefik pod while preserving source `10.99.0.1`; edge
   NetworkPolicy allows hub `10.99.0.1/32` on 80/8443 only.
4. **srv0 Traefik:** `websecure-proxy` trusts PROXY v2 only from
   `10.99.0.1/32`, recovers the browser IP, terminates `edge-tls`, runs route
   middlewares (geoblock/CrowdSec/Authelia/rate limits), and proxies via the
   `edge` ExternalName Service to the app Service. App-namespace
   `allow-traefik-ingress` admits Traefik; responses retrace the path.

HTTP for `home.*` uses the same tunnel to srv0:80 for ACME HTTP-01, where
`srv0` redirects to HTTPS except the cert-manager solver Ingress.

## 4. Every other rule in `apply-forwards.sh`

The same script also handles general public port mappings from `forwards.conf`,
which is where DNAT comes in.

### DNAT port map (`forwards.conf`)

Format: `<TCP|UDP> <PUBLIC_PORT> <TUNNEL_IP> <TARGET_PORT> [masq]`

For each line, `apply-forwards.sh up` adds:

1. **PREROUTING DNAT** — rewrite incoming traffic to public `vps0:port` to
   `<TUNNEL_IP>:<TARGET_PORT>`:

   ```text
   nat PREROUTING -p <PROTO> --dport <PUBLIC_PORT> -j DNAT --to-destination <TARGET_IP>:<TARGET_PORT>
   ```

2. **Direction-scoped FORWARD accepts** — outbound to the target and return from
   the target's exact source port:

   ```text
   FORWARD -o pubexp-server0 -d <TARGET_IP> -p <PROTO> --dport <TARGET_PORT> -j ACCEPT
   FORWARD -i pubexp-server0 -s <TARGET_IP> -p <PROTO> --sport <TARGET_PORT> -j ACCEPT
   ```

3. **Optional MASQUERADE** — if the line has the `masq` flag:

   ```text
   nat POSTROUTING -o pubexp-server0 -d <TARGET_IP> -p <PROTO> --dport <TARGET_PORT> -j MASQUERADE
   ```

   This rewrites the source to `10.99.0.1` (the tunnel interface's own IP). It's
   used when the target's reply would otherwise leave via its own default route
   instead of the tunnel. Without the masquerade, the target would try to reply
   to the real internet source IP directly, bypassing the tunnel. Unlike the
   fixed SNAT above, MASQUERADE picks the address from the outgoing interface.

The current entries are:

| Line | Meaning |
|---|---|
| `tcp 8887 10.99.0.4 22 masq` | **Preboot initramfs SSH.** vps0:8887 → `.4:22` with MASQ. `.4` is the initramfs WireGuard peer; it has no normal route back, so MASQ makes replies return to the hub. |
| `tcp 56881 10.99.0.3 56881` | **qBittorrent incoming peers.** No MASQ so qBittorrent sees the real peer IP. qBittorrent's default route is the tunnel, so replies go back naturally. |
| `udp 56881 10.99.0.3 56881` | Same for UDP BitTorrent traffic. |
| `udp 51820 10.99.0.2 51830 masq` | **Remote-access AmneziaWG VPN.** Public users connect to vps0:51820/UDP; DNAT sends them across the tunnel to srv0:51830/UDP. MASQ makes srv0's replies return via the hub. |

### Other rules in `apply-forwards.sh`

- **qBittorrent internet egress**

  ```text
  nat POSTROUTING -s 10.99.0.3 -o eth0 -j MASQUERADE
  ```

  qBittorrent sends its internet-bound traffic through the tunnel to the hub.
  The hub masquerades it out the public NIC so torrent peers see vps0's public
  IP, not home's connection.

- **MSS clamp on forwarded traffic into the tunnel** (as above).
- **Input accept for UDP 51822** (as above).
- **`down`** removes every exact rule (looping until each deletion fails),
  including old broad legacy rules from previous script versions. `up` always
  calls `down` first, so re-running the container never duplicates rules.

### The same hub's other peers (out of scope, but why the files mention them)

- **`10.99.0.3` — qBittorrent pod.**
  `targets/srv0/chart/templates/apps/qbittorrent.yaml` generates a Secret with
  `pubexp-qbt0.conf`; an init container runs `wg-quick up` inside the pod
  network namespace. It uses `Table = off` and custom `PostUp` routes:
  pod/service CIDRs and the hub's outer IP stay on `eth0`, everything else
  defaults to the tunnel. So BitTorrent egress leaves via vps0, while inbound
  peer connections arrive via the DNAT lines above.
- **`10.99.0.4` — preboot initramfs.** Installed by
  `scripts/preboot.sh public-exposure` via the dracut module; lets you SSH in
  and unlock LUKS before the root filesystem or K3s exists. It is a separate
  non-containerized WireGuard client and does not use the srv0 Compose sidecar.
- **Remote-access VPN.** User devices connect to vps0:51820/UDP (AmneziaWG
  `10.100.0.0/24` inside srv0's `ra-amneziawg0` at MTU 1180), relayed through
  the tunnel to srv0:51830 by the DNAT line above.
- **Reverse direction.** The tunnel is symmetric; srv0 can dial `10.99.0.1`.
  For example, D4TA FL0W on srv0 uses it to reach vps0's archive agent at
  `10.99.0.1:8788` (see `_proxy.tpl` `NO_PROXY` and
  `agentTunnelCidr: 10.99.0.1/32`).

---

## 5. Reliability and monitoring

### `tunnel-watch.sh` (srv0 client container)

The problem it solves: sometimes the home ISP/CGNAT pins the WireGuard UDP flow
to a degraded path — observed 15–40% loss and +30 ms RTT — while other traffic
on the same connection is fine. TCP over that collapses even though the raw
uplink is healthy. Creating a fresh UDP source port forces a new NAT mapping
and usually lands on a clean path.

Every 60 seconds, after a 60-second startup delay:

1. If `pubexp-client0` doesn't exist, wait.
2. **Outer reachability check:** `ping` the hub's outer endpoint IP (the one
   parsed from `Endpoint =` in the conf). If it fails, the WAN or hub is down —
   log once and skip; a dead WAN isn't a flow-pinning problem.
3. **Tunnel loss check:** ping `10.99.0.1` 50 times (`-i 0.2`, 2s timeout),
   parse packet-loss percentage.
4. If loss ≤ 5%: reset counters; if it had been recovering, log recovery.
5. If loss > 5% for **two consecutive checks**:
   - Pick a random UDP port in `40000–59999`.
   - `wg set pubexp-client0 listen-port <PORT>` — this rebinds the client's
     outer UDP socket, forcing a new NAT mapping.
   - Ping `10.99.0.1` a few times to generate traffic so vps0 learns the new
     endpoint immediately (WireGuard updates the peer endpoint from
     authenticated packets).
   - If `wg set` fails, fall back to cycling the interface with
     `wg-quick down/up`.
   - Wait 90 seconds to settle. After 3 unsuccessful rebinds in a row, back off
     for 30 minutes.

### `watch.sh` / `public-exposure-watch` (vps0)

This watches the preboot peer, not the srv0 web tunnel. Every 10 seconds it
looks up the peer whose `AllowedIPs` matches `10.99.0.4/32`, reads its latest
handshake time from `wg show latest-handshakes`, and when a new handshake
appears (after initial priming, with a 30-minute cooldown) prints:

```text
PREBOOT handshake: public-exposure-preboot-client-wg online
```

### Turning that line into an ntfy alert

vps0's `logtfy` runs a `generic_logs` module instance named
`public_exposure_preboot` (configured in `targets/vps0/compose/compose.configs.yaml`)
that watches `public-exposure-watch` logs for `PREBOOT handshake` and posts to
the module's `ntfyTopic`, which is `logtfy`.

logtfy builds the destination topic as `<TOPIC_PREFIX><NTFY_TOPIC>`:

- **Self-hosted ntfy** (served by srv0 at `https://ntfy.<SERVICES_DOMAIN>`):
  `topicPrefix` is `${TARGET}_services_` → topic `vps0_services_logtfy`.
- **Fallback ntfy.sh:** `topicPrefix` is `${NTFY_FALLBACK_PREFIX}` → topic
  `<NTFY_FALLBACK_PREFIX>logtfy`. The prefix must end with `_` so the topic reads
  cleanly, e.g. `abcd1234_logtfy`.

Because preboot happens while srv0 (and therefore the self-hosted ntfy on
`ntfy.home`) is down, the self-hosted delivery fails and logtfy posts the alert
to the **ntfy.sh fallback topic**. To get notified when the preboot client comes
online, subscribe to `<NTFY_FALLBACK_PREFIX>logtfy` on `https://ntfy.sh`.

The same prefix convention applies to other logtfy modules (for example `logtfy`
and `traefik` topic names on srv0's `ntfy.fallbackPrefix`).

---

## 6. Where the moving parts live

| Concern | File |
|---|---|
| Generate keys/confs + qbt keys | `scripts/public-exposure-keygen.sh` |
| Preboot client install | `scripts/preboot.sh` |
| vps0 hub container, Traefik passthrough config, pinned Traefik IP 172.19.0.7 | `targets/vps0/compose/compose.edge.yaml`, `compose.configs.yaml` |
| vps0 hub entrypoint / lifecycle | `targets/vps0/compose/files/public-exposure/server-entrypoint.sh` |
| vps0 iptables/NAT/MSS rules | `targets/vps0/compose/files/public-exposure/apply-forwards.sh` |
| Public port map | `targets/vps0/compose/files/public-exposure/forwards.conf` |
| Preboot handshake watcher | `targets/vps0/compose/files/public-exposure/watch.sh` |
| srv0 client sidecar | `targets/srv0/compose/compose.yaml` |
| srv0 host firewall + startup | `targets/srv0/compose/files/public-exposure/client-entrypoint.sh` |
| CGNAT path watchdog | `targets/srv0/compose/files/public-exposure/tunnel-watch.sh` |
| srv0 Traefik `websecure-proxy` + PROXY trust | `targets/srv0/chart/templates/base/network/traefik.yaml` |
| srv0 K8s NetworkPolicy allowing hub → Traefik | `targets/srv0/chart/templates/base/network/ingress-*.yaml` |
| qBittorrent pod peer config | `targets/srv0/chart/templates/apps/qbittorrent.yaml` |
| Design docs | `docs/README.md#tunnels-and-remote-access`, `docs/reference/platform.md#edge-and-routing`, `docs/reference/security.md` |

### Inspecting live rules (read-only)

On vps0 (the hub):

```bash
sudo iptables -S INPUT
sudo iptables -S FORWARD
sudo iptables -t nat -S
sudo iptables -t mangle -S FORWARD
```

On srv0 (the client):

```bash
sudo iptables -S INPUT
sudo iptables -S FORWARD
sudo iptables -t mangle -S FORWARD
sudo iptables -t mangle -S OUTPUT
```

`wg show pubexp-server0` on vps0 / `wg show pubexp-client0` on srv0 shows
interfaces and peer handshakes.

### Things that break the tunnel if changed accidentally

- **srv0's MTU 1280** — raising it without re-measuring causes silent stalls on
  large responses (TCP MSS clamp can only compensate if the interface MTU
  reflects reality).
- **vps0 Traefik container IP `172.19.0.7`** — the SNAT/FORWARD rules match
  only that IP. If Docker assigns a different IP, traffic won't match and the
  tunnel path dies.
- **DNAT/MASQ flags in `forwards.conf`** — removing `masq` on
  preboot/remote-access breaks the reply path; adding it to qBittorrent breaks
  real-peer-IP visibility.
- **Container lifecycle** — the iptables rules are installed when the container
  starts and removed when it stops; don't add persistent copies elsewhere.
- **Keys** — running `public-exposure-keygen.sh --force` rotates every peer key
  and invalidates all existing clients (srv0 host, qBittorrent, preboot) until
  their confs/values are redeployed.
- **Endpoint resolution** — `PUBLIC_EXPOSURE_HOST` is resolved to an IP when
  the confs are generated; if vps0's IP changes, re-run the keygen script
  (without `--force` keeps keys) and copy the updated hub conf.
