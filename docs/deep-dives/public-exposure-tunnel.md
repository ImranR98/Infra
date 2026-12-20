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

WireGuard is a virtual network card plus encryption. Each machine creates a
network interface — `pubexp-server0` on vps0 and `pubexp-client0` on srv0. From
the kernel's point of view these are just interfaces with IP addresses:

- vps0: `10.99.0.1`
- srv0: `10.99.0.2`

Packets routed into that interface are encrypted and wrapped in a normal UDP
packet addressed to the other machine's public IP and UDP port. Packets
arriving in that UDP port are decrypted and appear to the kernel as if they
arrived on the virtual interface.

So routing, iptables, TCP, HTTP — none of it knows or cares about WireGuard.
They just see a private point-to-point link between `10.99.0.1` and
`10.99.0.2`.

### Keys

Each side has a Curve25519 key pair:

- `server.key` / `server.pub` on vps0
- `client.key` / `client.pub` on srv0
- plus separate keys for the other peers (`qbt`, `pre0`)

Each side keeps its private key local and is configured with the *other* side's
public key. WireGuard proves identity with these keys; there is no certificate
authority, username, or password. If the keys match, the packet is accepted. If
they don't, it's dropped.

### `AllowedIPs` is two things at once

In WireGuard configs, `AllowedIPs` is both:

1. **a routing rule** — "send packets for these destination IPs into this
   tunnel", and
2. **a source-IP allowlist** — "only accept packets claiming to come from
   these IPs from this peer".

The generated configs (without private keys) look like this:

**vps0 hub — `pubexp-server0.conf`**

```ini
[Interface]
Address    = 10.99.0.1/32
ListenPort = 51822
MTU        = 1280
PrivateKey = <VPS0_SERVER_PRIVATE_KEY>

[Peer]
# srv0 host
PublicKey  = <SRV0_CLIENT_PUBLIC_KEY>
AllowedIPs = 10.99.0.2/32

# ... other peers .3 and .4 ...
```

**srv0 client — `pubexp-client0.conf`**

```ini
[Interface]
PrivateKey = <SRV0_CLIENT_PRIVATE_KEY>
Address    = 10.99.0.2/32
MTU        = 1280

[Peer]
PublicKey  = <VPS0_SERVER_PUBLIC_KEY>
AllowedIPs = 10.99.0.1/32
Endpoint   = <VPS0_PUBLIC_IP>:51822
PersistentKeepalive = 25
```

What this means:

- srv0 only sends traffic for `10.99.0.1` into the tunnel; its normal internet
  and LAN routes are untouched. Its peer entry also accepts only packets whose
  source is `10.99.0.1`.
- vps0 accepts only source `10.99.0.2` from srv0's peer entry, and routes
  replies for `10.99.0.2/32` back to that peer.
- Together, each side owns its own tunnel IP and filters the other side's source
  IP through the peer entry.

### Handshake, NAT, and keepalive

srv0 is behind the home router/CGNAT, so it has no stable inbound address. That's
why srv0 is the **client** and vps0 is the **server**:

1. srv0 sends a WireGuard handshake UDP packet from an ephemeral local port out
   to `<VPS0_PUBLIC_IP>:51822`.
2. The home router NAT records a mapping for that UDP flow.
3. vps0 receives it, verifies the key, and remembers srv0's current outer
   `IP:port`.
4. vps0 can now send packets back through that mapping.

WireGuard re-handshakes periodically and whenever traffic resumes.
`PersistentKeepalive = 25` sends a small packet every 25 seconds so the home NAT
mapping doesn't expire while idle. Because vps0 learns the client's outer
address from authenticated packets, a changing home IP or NAT port works — srv0
just dials out again. Any upstream NAT or encapsulation on the srv0 side is
transparent to WireGuard.

The server listens on UDP **51822**. On srv0, no `ListenPort` is set, so its
outer UDP port is random. That matters later for `tunnel-watch.sh`.

### Why MTU is pinned to 1280

Every layer adds headers. A TCP packet inside our tunnel becomes:

```text
[ outer IP + UDP + WireGuard header (~60 bytes over IPv4) ]
    [ inner IP + TCP + payload ]
```

If the srv0 upstream path already has its own encapsulation or a reduced MTU,
subtract that overhead too. In the reference deployment the upstream path is
1420, so `1420 - 60 = 1360` is the absolute maximum inner packet; 1280 leaves
margin and is also small enough for the nested remote-access VPN
(`ra-amneziawg0`, MTU 1180). Even on a plain 1500-byte MTU WAN, keep 1280
unless you re-measure your own path.

WireGuard won't fragment oversized inner packets, so a sender that assumes
1500-byte packets will see connections stall or hang. The fix is **TCP MSS
clamping**: the routers rewrite the "maximum segment size" option in TCP SYN
packets to fit the path, so both ends agree to send smaller TCP segments. Both
vps0 and srv0 add MSS clamp rules. This is why the MTU is static and documented
as "do not raise without re-measuring".

---

## 2. The two containers

Both sides use the `linuxserver/wireguard` image, but with custom entrypoints,
`network_mode: host`, `NET_ADMIN`, and `restart: always`. Host networking means
the WireGuard interface and iptables rules they create live in the **host's**
network namespace — there is no Docker bridge in front of the tunnel.

### vps0: `public-exposure-server-wg`

Defined in `targets/vps0/compose/compose.yaml`.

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

### Step 1 — DNS and arrival at vps0

Public DNS for `*.home.example.com` points at vps0's public IP. The browser
opens TCP to port 443. Docker publishes vps0's 80/443 to the Traefik container,
pinned at **172.19.0.7** on the `traefik` Docker network.

### Step 2 — vps0 Traefik decides "this belongs to srv0"

In `targets/vps0/compose/compose.yaml` (`configs.traefik_dynamic`):

```yaml
tcp:
  serversTransports:
    public-exposure-proxy:
      proxyProtocol:
        version: 2
  routers:
    https-to-public-exposure:
      rule: "HostSNI(`home.${BASE_SERVICES_DOMAIN}`) || HostSNI(`*.home.${BASE_SERVICES_DOMAIN}`)"
      entryPoints: [websecure]
      service: https-public-exposure
      tls:
        passthrough: true
  services:
    https-public-exposure:
      loadBalancer:
        serversTransport: public-exposure-proxy
        servers:
          - address: "10.99.0.2:8443"
```

Key points:

- The rule matches **only the TLS SNI hostname**. Traefik does not decrypt the
  connection (`tls.passthrough: true`); it just forwards raw TLS bytes. So
  vps0's own certificates and middlewares never handle `home.*` traffic.
- It connects to `10.99.0.2:8443` — the srv0 tunnel IP and srv0 Traefik's
  dedicated `websecure-proxy` port.
- `proxyProtocol: version: 2` makes vps0 prepend a small PROXY protocol header
  before the TLS bytes, carrying the browser's real IP and port. Without it,
  srv0 would only see `10.99.0.1` as every client's address.

There's also an HTTP router on port 80:

```yaml
http:
  routers:
    http-to-public-exposure:
      rule: "Host(`home.${BASE_SERVICES_DOMAIN}`) || Host(`*.home.${BASE_SERVICES_DOMAIN}`)"
      entryPoints: [web]
      service: http-public-exposure
      priority: 100
  services:
    http-public-exposure:
      loadBalancer:
        servers:
          - url: "http://10.99.0.2:80"
```

That sends plain HTTP for home hosts into the tunnel too. This matters for two
things:

- srv0's HTTP→HTTPS redirect, and
- **cert-manager HTTP-01 challenges** for srv0's own `edge-tls` certificate.

Why HTTP-01 on srv0? cert-manager (v1.21.3 in this repo) supports only HTTP-01
and DNS-01, not TLS-ALPN-01. vps0 meanwhile uses Traefik's built-in ACME via
TLS-ALPN-01 (ACME TLS-ALPN-01 on vps0's own listener) so it doesn't intercept
`/.well-known/acme-challenge/` on port 80; HTTP challenges for `home.*`
hostnames can therefore pass through the tunnel to srv0. On srv0, cert-manager
creates an HTTP-01 solver Ingress (priority 42, beating the web→websecure
redirect's priority 10) that routes to the solver pod on port 8089; the
`allow-acme-solver` NetworkPolicy allows Traefik to reach that pod. So
`http://<HOST>/.well-known/acme-challenge/...` → vps0:80 → tunnel → srv0:80 →
solver.

Priority 100 makes the `http-to-public-exposure` router beat vps0's catch-all
HTTP→HTTPS redirect router, which has priority 1.

### Step 3 — The packet leaves the Traefik container and hits vps0's host

The Traefik container sends a packet from `172.19.0.7:xxxxx` to
`10.99.0.2:8443`. `10.99.0.2` is not on Docker's `172.19.0.0/24` network, so
the container sends it to its default gateway `172.19.0.1` — the vps0 host.

The host routes it via `pubexp-server0` (because WireGuard installed a route for
`10.99.0.2/32` through that interface). Along the way, netfilter hooks run.
A quick glossary:

- **Tables**: `nat` rewrites addresses/ports, `filter` accepts/drops packets,
  `mangle` edits packet fields like TCP MSS.
- **PREROUTING** — before the routing decision, for packets arriving from
  somewhere.
- **FORWARD** — host is passing a packet between two interfaces (here: Docker
  bridge → tunnel).
- **POSTROUTING** — after the routing decision, on the way out.
- **INPUT** — packet is destined for the host itself.
- **DNAT** — rewrite destination IP/port.
- **SNAT** — rewrite source IP to a fixed address.
- **MASQUERADE** — SNAT to whatever IP the outgoing interface has.
- **Conntrack** remembers each rewrite and automatically reverses it for reply
  packets.

### Step 4 — vps0's iptables rules for the tunnel

All installed by `targets/vps0/compose/files/public-exposure/apply-forwards.sh`.
Constants at the top:

```bash
IF=pubexp-server0
HUB_ADDR=10.99.0.1
QBIT_ADDR=10.99.0.3
WG_PORT=51822
PUBLIC_IF=eth0
TRAEFIK_IP=172.19.0.7
HOME_PROXY_IP=10.99.0.2
HOME_PROXY_PORT=8443
```

For the srv0 web path, `up` installs exactly these rules:

1. **Accept WireGuard UDP on the host**

   ```text
   INPUT -p udp --dport 51822 -j ACCEPT
   ```

   The reference vps0 has UFW default-deny, so this raw iptables rule is what
   lets the tunnel's UDP packets reach the host. Inserted at position 1.

2. **Rewrite the source to the hub's tunnel IP**

   ```text
   nat POSTROUTING -s 172.19.0.7 -o pubexp-server0 -j SNAT --to-source 10.99.0.1
   ```

   Only the Traefik container's pinned IP is rewritten. Why:
   - `172.19.0.7` is a Docker-private address srv0 knows nothing about.
   - srv0's NetworkPolicy only allows `10.99.0.1/32`, and srv0 Traefik only
     trusts PROXY protocol from `10.99.0.1/32`.
   - Using a fixed SNAT source (not MASQUERADE) makes the source deterministic.

3. **Allow only Traefik → srv0:8443 forward, both directions**

   ```text
   FORWARD -s 172.19.0.7 -o pubexp-server0 -d 10.99.0.2 -p tcp --dport 8443 -j ACCEPT
   FORWARD -i pubexp-server0 -s 10.99.0.2 -d 172.19.0.7 -p tcp --sport 8443 -j ACCEPT
   ```

   This is intentionally not a broad `-i/-o pubexp-server0 -j ACCEPT`. Only
   this exact TCP flow between the Traefik container and srv0:8443 is
   forwarded. The return rule matches `--sport 8443` so it only accepts replies
   from that service.

4. **MSS clamp on packets going into the tunnel**

   ```text
   mangle FORWARD -o pubexp-server0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
   ```

So the packet is SNAT'd to `10.99.0.1`, allowed through FORWARD, and handed to
`pubexp-server0`.

> **Note on the HTTP (port 80) tunnel path:** the script's explicit FORWARD
> accepts target TCP 8443 only. The `http-to-public-exposure` router sends
> `home.*` HTTP traffic to `10.99.0.2:80`; that path is accepted today by
> Docker's own per-bridge `DOCKER-FORWARD -i br-... -j ACCEPT` rule, while the
> SNAT rule above matches on source/interface (not port) so it rewrites the
> source to `10.99.0.1` for port 80 as well. If you tighten Docker's FORWARD
> chain, add matching explicit port-80 accepts.

### Step 5 — WireGuard encryption and the outer trip

The vps0 WireGuard interface encrypts the inner packet (`10.99.0.1 →
10.99.0.2:8443`) and sends it as a UDP packet from vps0's public IP:51822 to
the outer endpoint it last learned from srv0. That UDP packet travels over the
internet and through any NAT/encapsulation on the srv0 side to reach srv0.

### Step 6 — srv0 decrypts and delivers it

srv0's WireGuard verifies/decrypts the packet, sees source `10.99.0.1` (allowed
for the hub peer), destination `10.99.0.2`, and injects it as arriving on
`pubexp-client0`.

- The raw iptables `INPUT` accept lets host-destined traffic in.
- Port 8443 is a Kubernetes `hostPort` on srv0's Traefik DaemonSet pod
  (`targets/srv0/k3s-base/templates/traefik.yaml`). The CNI DNATs it to the
  Traefik pod, which is why the `FORWARD` accepts matter too.

Before Traefik sees it, the Kubernetes NetworkPolicy in
`targets/srv0/k3s-base/templates/namespace-ingress-policies.yaml` applies:

```yaml
- from:
    - ipBlock:
        cidr: 10.99.0.1/32
  ports:
    - protocol: TCP
      port: 80
    - protocol: TCP
      port: 8443
```

This is part of the edge namespace's policy for Traefik pods. The full
`allow-traefik-ingress` policy allows:

- pods from any namespace on TCP 80, 443, 8000, 8443
- the public-exposure hub `10.99.0.1/32` on TCP 80 and 8443
- remote-access VPN clients `10.100.0.0/24` on TCP 80 and 443
- LAN clients (`LAN_CIDR`) on TCP 80 and 443

So from outside the cluster, `8443` is reachable only by the tunnel hub
(`10.99.0.1`), not by LAN or VPN clients. That prevents local clients from
bypassing the public edge's assumptions or sending fake PROXY protocol headers.
(Cluster pods are also allowed on 8443 by the first rule.)

### Step 7 — srv0 Traefik (`websecure-proxy`)

From `targets/srv0/k3s-base/templates/traefik.yaml`:

- Listener `websecure-proxy` on port 8443, hostPort 8443.
- `--entryPoints.websecure-proxy.proxyProtocol.trustedIPs=10.99.0.1/32` — it
  reads the PROXY protocol header **only** from the hub's tunnel IP. That
  recovers the browser's real IP for geoblock/CrowdSec/Authelia and logging.
- Same middlewares (`edge-hsts`) and provider setup as the rest;
  `EDGE_ROUTES` generates `IngressRoute` resources. Public routes attach to 8443
  as well as 443; private routes attach only to 443 and carry `private-access`.
- TLS terminates here using the `edge-tls` cert (exact-SAN cert managed by
  cert-manager). Then the matching `IngressRoute` applies geoblock/CrowdSec/
  Authelia and forwards to the app Service.

The response retraces the path in reverse. Conntrack on vps0 un-SNATs the
destination back to `172.19.0.7`; WireGuard encrypts/decrypts each way; the
browser gets its response.

---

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
  `targets/srv0/k3s-apps/templates/qbittorrent.yaml` generates a Secret with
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
`public_exposure_preboot` (configured in `targets/vps0/compose/compose.yaml`)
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
and `traefik` topic names on srv0's `NTFY_FALLBACK_PREFIX`).

---

## 6. Where the moving parts live

| Concern | File |
|---|---|
| Generate keys/confs + qbt keys | `scripts/public-exposure-keygen.sh` |
| Preboot client install | `scripts/preboot.sh` |
| vps0 hub container, Traefik passthrough config, pinned Traefik IP 172.19.0.7 | `targets/vps0/compose/compose.yaml` |
| vps0 hub entrypoint / lifecycle | `targets/vps0/compose/files/public-exposure/server-entrypoint.sh` |
| vps0 iptables/NAT/MSS rules | `targets/vps0/compose/files/public-exposure/apply-forwards.sh` |
| Public port map | `targets/vps0/compose/files/public-exposure/forwards.conf` |
| Preboot handshake watcher | `targets/vps0/compose/files/public-exposure/watch.sh` |
| srv0 client sidecar | `targets/srv0/compose/compose.yaml` |
| srv0 host firewall + startup | `targets/srv0/compose/files/public-exposure/client-entrypoint.sh` |
| CGNAT path watchdog | `targets/srv0/compose/files/public-exposure/tunnel-watch.sh` |
| srv0 Traefik `websecure-proxy` + PROXY trust | `targets/srv0/k3s-base/templates/traefik.yaml` |
| srv0 K8s NetworkPolicy allowing hub → Traefik | `targets/srv0/k3s-base/templates/namespace-ingress-policies.yaml` |
| qBittorrent pod peer config | `targets/srv0/k3s-apps/templates/qbittorrent.yaml` |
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
