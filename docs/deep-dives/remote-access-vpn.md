# Remote-access AmneziaWG VPN

Back to [docs index](../README.md).

This page explains the user-facing AmneziaWG VPN that lets a laptop or phone
join the home network from outside. Public clients dial **vps0** on UDP
**51820**; the server is srv0's host-netns interface **`ra-amneziawg0`**
(`10.100.0.0/24`), reached through the public-exposure WireGuard tunnel. For
WireGuard basics see [Public-exposure tunnel](public-exposure-tunnel.md); this
page covers the nested VPN, obfuscation, routing, DNS, and edge integration.

## The one-sentence version

A device with an AmneziaWG profile sends obfuscated WireGuard UDP traffic to
`<vps0-host>:51820`; vps0 DNATs and masquerades it across the public-exposure
tunnel to srv0's `10.99.0.2:51830`, where the host-netns `amneziawg-go` server
terminates it, assigns the client a `10.100.0.x` address, and routes its
traffic to srv0 Traefik/apps, the LAN, or the internet.

```text
User device (AmneziaWG profile: 10.100.0.2/32, DNS 10.100.0.1, MTU 1180)
   │  UDP :51820, obfuscated AmneziaWG, AllowedIPs = 0.0.0.0/0 (full tunnel)
   ▼
vps0 public IP :51820/udp
   │  PREROUTING DNAT  ──► 10.99.0.2:51830
   │  POSTROUTING MASQUERADE ──► source 10.99.0.1
   │  public-exposure tunnel: pubexp-server0 (10.99.0.1) ↔ pubexp-client0 (10.99.0.2)
   ▼
srv0 host :51830/udp  (hostNetwork pod, userspace amneziawg-go)
   │  interface ra-amneziawg0 = 10.100.0.1/24, MTU 1180
   ├── DNS 10.100.0.1:53  (remote-access-dns CoreDNS, bound only to the tunnel IP)
   ├── Traefik 10.100.0.1:443 (hostPort; edge-tls + private-access + routes) → app pod
   ├── cluster pods/services  (real 10.100.0.x source kept by NAT RETURN rules)
   └── LAN / internet  (MASQUERADEd to srv0's outgoing IP; replies come back)
```

Placeholders: `<vps0-host>`, `<SERVICES_DOMAIN>`, `<LAN_CIDR>`, and
`<platform-namespace>` (chart default `platform`). Never commit a client
profile: it contains private keys.

## 1. Concepts from scratch

- **Network namespace (netns)** is the kernel's isolated copy of interfaces,
  routes, and firewall rules. `hostNetwork: true` makes a pod share the node's
  netns instead of getting its own, so `ra-amneziawg0`, routes, and iptables
  rules exist on srv0 where the public-exposure tunnel's `10.99.0.2` lives.
- **TUN device** is a virtual network card letting userspace receive/inject IP
  packets. The VPN container mounts host `/dev/net/tun` and builds
  `ra-amneziawg0` on it.
- **UAPI socket** is the userspace API: kernel WireGuard uses netlink, while
  `amneziawg-go` exposes a Unix socket so `awg`/`awg-quick` can read/change the
  interface. Server and `conn-notify` share `/var/run/amneziawg` (`emptyDir`).
- **iptables**: `nat` rewrites addresses/ports, `filter` accepts/drops;
  `PREROUTING` runs before routing, `INPUT` is host-destined, `FORWARD` is
  traffic through the host, `POSTROUTING` runs before leaving. **DNAT** rewrites
  destination; **SNAT** rewrites source to a fixed IP; **MASQUERADE** rewrites
  source to the outgoing interface IP; **RETURN** stops the current chain so
  later rules are skipped; conntrack reverses rewrites for replies.
- **AllowedIPs** is both a route ("send these destinations into the tunnel") and
  a peer source allowlist ("accept only these sources from this peer").
- **DNS split-horizon** answers the same name differently by client. VPN clients
  use `10.100.0.1`, which maps every `<SERVICES_DOMAIN>` name to srv0's tunnel
  address so normal URLs keep working.
- **MTU** is the largest IP packet an interface sends. Encapsulation adds
  headers/padding, so the inner VPN MTU must be smaller than the outer tunnel's
  or large packets silently stall.

## 2. AmneziaWG vs vanilla WireGuard

AmneziaWG keeps WireGuard's core (Curve25519 keys, virtual interface,
`AllowedIPs`, UDP handshake) and adds **traffic obfuscation** so packets do not
look like recognizable WireGuard to deep-packet inspection. Stock WireGuard
clients cannot parse the extra fields or obfuscated packet format.

`ra-amneziawg-keygen.sh` generates one shared obfuscation set and writes it
into the server config and every client profile:

```ini
# Server /wg/ra-amneziawg0.conf (key lines omitted)
[Interface]
Address = 10.100.0.1/24
ListenPort = 51830
MTU = 1180
S1 = <20-100>   # S1-S4: four distinct random values
S2 = <20-100>
S3 = <20-100>
S4 = <20-100>
H1 = <100000-999999>   # H1-H4: four distinct random values
H2 = <100000-999999>
H3 = <100000-999999>
H4 = <100000-999999>
HeaderProtectionKey = <generated key>
ContentPaddingAddition = 0-64

[Peer] # client1
PublicKey = <client1 public key>
PresharedKey = <client1 PSK>
AllowedIPs = 10.100.0.2/32
```

Each `/wg/<client>.conf` also has the shared `S1`–`S4`, `H1`–`H4`,
`HeaderProtectionKey`, and `ContentPaddingAddition`, plus client-only fields
and the full-tunnel peer:

```ini
[Interface]
PrivateKey = <client private key>
Address = 10.100.0.2/32
DNS = 10.100.0.1
MTU = 1180
Jc = 4
Jmin = 40
Jmax = 70
I1 = <b 0x160301><r 64>
I2 = <rd 32>
I3 = <rc 64>
I4 = <t>
I5 = <r 128>

[Peer]
PublicKey = <server public key>
PresharedKey = <client1 PSK>
Endpoint = <vps0-host>:51820
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
```

`AllowedIPs = 0.0.0.0/0` makes clients full-tunnel (all traffic including DNS
and internet enters the VPN); server peer `/32` `AllowedIPs` select the peer
and provide return routes.

### The obfuscation parameters

Exact wire semantics belong to the AmneziaWG protocol (upstream docs, not
defined in this repo); this repo only chooses the values in
`ra-amneziawg-keygen.sh`. In plain English:

| Parameter | What it means in plain English |
|---|---|
| `S1`–`S4` | Random-junk prefix sizes added before the four WireGuard packet types (Init, Response, Cookie, Data) to hide their standard lengths. Keygen picks four distinct random values 20–100; its comment says values must be at least 12 when header protection is on, and writes the same values to the server and every client. |
| `H1`–`H4` | Four distinct random message-type identifiers replacing WireGuard's fixed packet-type numbers. Keygen picks distinct values 100000–999999 and writes the same values to the server and every client. |
| `HeaderProtectionKey` | Generated with `awg genkey` (stored as `server.hpk`) and copied into the server and every client; used for AmneziaWG header protection. |
| `ContentPaddingAddition` | `0-64`: adds a random amount of content padding to transport packets so sizes vary. Keygen writes `0-64` into both server and client profiles. It consumes MTU headroom. |
| `Jc`, `Jmin`, `Jmax` | Client-side junk burst: keygen sets `Jc=4`, `Jmin=40`, `Jmax=70` (junk packets around connection setup). Client-only. |
| `I1`–`I5` | Client-side imitation/junk packets built from literal bytes, random bytes/digits/letters, or timestamps. For example keygen sets `I1 = <b 0x160301><r 64>` (literal TLS-record-prefix bytes plus 64 random bytes). Client-only. |
| `PresharedKey` | Extra per-client symmetric secret mixed into the handshake; the matching PSK is in that client's server `[Peer]`. |

Values keygen shares across server and client profiles (`S1`–`S4`, `H1`–`H4`,
`HeaderProtectionKey`) must agree for obfuscation to work; the per-client
`PresharedKey` must match that client's `[Peer]`. `Jc`/`Jmin`/`Jmax` and
`I1`–`I5` are written only on the client side.

### Why userspace `amneziawg-go`

This deployment does not install an AmneziaWG kernel module; the kernel
WireGuard module does not implement these obfuscation fields. The pod uses the pinned
`amneziavpn/amneziawg-go` image and starts with:

```bash
WG_QUICK_USERSPACE_IMPLEMENTATION=amneziawg-go awg-quick up /wg/ra-amneziawg0.conf
```

It runs the protocol in userspace, creates the TUN-backed interface, and exposes
the UAPI socket. The main container therefore needs `NET_ADMIN` (create
interface + install host iptables rules) and `/dev/net/tun`; keygen needs
neither `NET_ADMIN` nor TUN. The `conn-notify` sidecar also runs without
`NET_ADMIN`/TUN, but mounts the shared socket volume, `/wg` read-only (for
peer-name lookup), and `/scripts` read-only.

### MTU 1180 nested inside 1280

Both server and clients use **MTU 1180**. The public-exposure tunnel is static
at **1280** ([why](public-exposure-tunnel.md#why-mtu-is-pinned-to-1280)), so the
remote-access VPN is nested inside that outer tunnel. A packet on
`ra-amneziawg0` gains its own IP/UDP/AmneziaWG headers, junk/padding, and header
protection before the public-exposure tunnel wraps it again. 1180 leaves
headroom inside the 1280 outer budget; neither layer fragments oversized inner
packets, so raising it without re-measuring makes large responses/TLS transfers
hang. (The keygen comment says 1340 while current docs pin the outer tunnel at
1280; the value in use is 1180.) Keep both ends at 1180.

## 3. Server lifecycle, storage, and client profiles

Everything is in `targets/srv0/k3s-base/templates/vpn.yaml`; namespaced
objects render into `PLATFORM_NAMESPACE` (`platform` by default; the PV is
cluster-scoped with its claimRef there). It is a privileged namespace because
the pod is host-network, mounts `/dev/net/tun`, adds `NET_ADMIN`, and uses
NFS/host storage.

### Static PV/PVC and dedicated NFS export

Keys, obfuscation parameters, server config, and profiles live on a static RWX
16Mi volume: PV `remote-access-amneziawg-pv` (`Retain`, CSI `nfs.csi.k8s.io`,
share `/remote-access` on `nfs-server.base.svc.cluster.local`, `nfsvers=4.2`,
`hard`, `noatime`, `nconnect=4`) and PVC `remote-access-amneziawg-pvc` in
`PLATFORM_NAMESPACE`, mounted at `/wg`. The NFS export `/exports/remote-access`
is a dedicated `no_root_squash` exception (clients bounded to `LAN_CIDR` + pod
CIDR `10.42.0.0/16`, never `*`) backed by
`k3s_live_state/app-data/base/remote-access-amneziawg-pvc` under the infra
state tree; keygen writes as root while `/exports/apps` uses `root_squash`, so
do not widen this exception or add another without review. Keygen uses
`umask 077`, `chmod 700 /wg`, and `chmod 600` on key/profile files. The chart
comment calls the PVC auto-backup, but the PVC manifest has no
`auto-backup: "true"` label; verify backup coverage if you rely on it.

### Pod shape

The Deployment has `replicas: 1` and `strategy: Recreate` (two hostNetwork pods
on one node cannot own the same VPN interface), `hostNetwork: true` (rules must
live in srv0's netns), `nodeSelector:
infra.local/external-exposed: "true"` (pinned to srv0, reached by the
public-exposure tunnel at `10.99.0.2`), `dnsPolicy: ClusterFirstWithHostNet` (so
`conn-notify` resolves ntfy), and `automountServiceAccountToken: false`. SELinux
`type: spc_t`, `level: s0` allow host-netns operations (`container_t` is denied)
and stop kubelet MCS relabeling from breaking the config volume.

- Init `keygen`: the pinned `amneziavpn/amneziawg-go` image runs
  `/scripts/keygen.sh` with endpoint/client env, drops `ALL`, no privilege
  escalation, `tiny` tier.
- Main `amneziawg`: runs `/scripts/start.sh`; drops `ALL`, adds only
  `NET_ADMIN`; mounts `/wg` and `/scripts` read-only, shared
  `/var/run/amneziawg` `emptyDir`, and host `/dev/net/tun`.
- Sidecar `conn-notify`: runs `/scripts/notify.sh`; mounts `/wg`, `/scripts`,
  and `/var/run/amneziawg`; no `NET_ADMIN`.
- A `checksum/config` annotation hashes the three scripts plus endpoint and
  client-list values so changes trigger a rollout.
- ConfigMap `remote-access-amneziawg-scripts`, Secret
  `remote-access-amneziawg-ntfy-token`, and the `/dev/net/tun` `hostPath`.

### Keygen: idempotent generation and rotation caveats

`ra-amneziawg-keygen.sh` runs on every pod start:

1. It requires `REMOTE_ACCESS_AMNEZIAWG_ENDPOINT`; client names are a
   space-separated `REMOTE_ACCESS_AMNEZIAWG_CLIENTS` list (default
   `client1 client2` if empty). Clients get `10.100.0.<i+1>/32` in order:
   first `.2`, second `.3`, etc.
2. If `/wg/ra-amneziawg0.conf` exists and is non-empty, it **never
   regenerates** anything; it only warns if a listed client's
   `/wg/<client>.conf` is missing and exits 0. Restarts, upgrades, and redeploys
   preserve all keys and working devices.
3. Only when the server config is absent/empty does it generate fresh server
   keys (`server.key`/`server.pub`), header-protection key (`server.hpk`), a
   key pair and PSK per client, shared `S1`–`S4`/`H1`–`H4` values,
   `ContentPaddingAddition = 0-64`, the server config with every client
   `[Peer]` (`Address = 10.100.0.1/24`, `ListenPort = 51830`, `MTU = 1180`),
   and each `/wg/<client>.conf` (`10.100.0.x/32`, `DNS = 10.100.0.1`, endpoint,
   `AllowedIPs = 0.0.0.0/0`, `PersistentKeepalive = 25`). Key material is
   written to files, never printed.

Rotation caveats:

- **Adding a client later does not create its profile.** Changing
  `REMOTE_ACCESS_AMNEZIAWG_CLIENTS` rolls the pod, but keygen sees the existing
  server config, warns that the new profile is missing, and exits. The only
  regeneration path is deleting `ra-amneziawg0.conf` on the PVC and replacing
  the pod (keygen is an init container, so a container restart alone does not
  rerun it; the running containers mount `/wg` read-only, so deletion needs a
  host/PVC writer). That regenerates **all** keys, PSKs, and obfuscation
  parameters.
- **Removing a client does not revoke it immediately** — the early-exit leaves
  the old peer in the server config.
- **Changing `REMOTE_ACCESS_AMNEZIAWG_ENDPOINT` does not rewrite existing
  profiles** — regenerate and re-fetch for endpoint changes. **Full regeneration
  invalidates every device**; treat deleting `ra-amneziawg0.conf` on the PVC as
  a deliberate key rotation and re-import fresh profiles everywhere.

### Start container and cleanup

`ra-amneziawg-start.sh` runs as root in the host netns. It calls `cleanup()`
first (clearing leftover state from a `SIGKILL`ed pod), then runs
`WG_QUICK_USERSPACE_IMPLEMENTATION=amneziawg-go awg-quick up
/wg/ra-amneziawg0.conf` (creating `ra-amneziawg0` with `10.100.0.1/24`, MTU
1180, UDP 51830, and the `10.100.0.0/24` route), installs the section 4 rules,
traps `TERM`/`INT`, and sleeps so signals are handled promptly. `cleanup()`
runs `awg-quick down`, deletes the interface if present, removes
`/var/run/amneziawg/ra-amneziawg0.sock`, and loops `iptables -D` until all
three NAT rules and two FORWARD rules are gone.

### Fetching a client profile: `scripts/remote-access-client.sh`

Run on a machine with an unlocked kubeconfig (see
`scripts/kubeconfig-unlock.sh` on srv0):

```bash
bash scripts/remote-access-client.sh <client>
# writes config/$(hostname)/remote-access/<client>.conf (mode 0600)
bash scripts/remote-access-client.sh <client> --stdout   # print instead
```

The script runs `kubectl ... exec -c amneziawg deploy/remote-access-amneziawg
-- cat "/wg/$client.conf"` from the PVC mount, rejects missing/invalid profiles
(no `[Interface]` line), and writes under the gitignored `config/` tree with
`umask 077`. **Namespace caveat:** the script currently hardcodes `-n base`,
while `vpn.yaml` renders the Deployment into `PLATFORM_NAMESPACE` (default
`platform`). Adjust/bypass that namespace if the pod lives in `platform`; a
wrong namespace produces the same "no profile ..." error as a wrong client
name. Import the `.conf` into an AmneziaWG-capable app and keep it private.

## 4. Host-netns networking: NAT and firewall

The server has `10.100.0.1/24` on `ra-amneziawg0`, giving a connected route for
`10.100.0.0/24`; each peer's `AllowedIPs` `/32` identifies its tunnel IP and
per-client PSK. After `awg-quick up`, `ra-amneziawg-start.sh` installs:

```text
iptables -t nat -A POSTROUTING -s 10.100.0.0/24 -d 10.42.0.0/16 -j RETURN
iptables -t nat -A POSTROUTING -s 10.100.0.0/24 -d 10.43.0.0/16 -j RETURN
iptables -t nat -A POSTROUTING -s 10.100.0.0/24 ! -o ra-amneziawg0 -j MASQUERADE

iptables -I FORWARD 1 -s 10.100.0.0/24 -j ACCEPT
iptables -I FORWARD 1 -d 10.100.0.0/24 -j ACCEPT
```

- **`RETURN` for pod CIDR `10.42.0.0/16` and service CIDR `10.43.0.0/16`**:
  cluster traffic keeps its real `10.100.0.x` source. srv0 already routes
  replies to `10.100.0.0/24` via `ra-amneziawg0`, and preserving source lets
  NetworkPolicies, `private-access`, logs, rate limits, and CrowdSec see the
  actual client. `RETURN` must precede MASQUERADE.
- **`MASQUERADE` (`! -o ra-amneziawg0`)**: LAN devices and internet hosts have
  no route back to `10.100.0.0/24`, so replies to a raw VPN source would go to
  their default gateway and be lost. Masquerading makes source srv0's outgoing
  interface IP so replies return to srv0; conntrack restores destination
  `10.100.0.x` and routes into `ra-amneziawg0`. `! -o` avoids rewriting traffic
  already heading out the tunnel.
- **`FORWARD` accepts at top**: Docker sets host `FORWARD` to `DROP` and
  kube-router only accepts pod traffic, so VPN ↔ LAN/WAN forwarding needs these
  subnet-scoped accepts.

`scripts/k3s-node-prep.sh` adds `10.100.0.0/24` (alongside `10.42.0.0/16` and
`10.43.0.0/16`) as a trusted-zone source for firewalld, or as
`ufw allow from 10.100.0.0/24` for UFW. `ra-amneziawg0` appears at runtime so
firewalld never binds it to a zone; trusting the source subnet covers it. The
`lan-to-pods` firewalld policy lets LAN clients reach Traefik hostPorts through
the forward path into the trusted pod/overlay/VPN zone. All iptables rules are
lifecycle-bound to the pod and removed by `cleanup()`; do not install
persistent copies elsewhere.

## 5. DNS: split-horizon for VPN clients

`remote-access-dns` is a separate hostNetwork CoreDNS Deployment in `vpn.yaml`:

```text
# Corefile
.:53 {
    bind 10.100.0.1
    file /etc/coredns/zone.db <SERVICES_DOMAIN>
    forward . 127.0.0.53
    cache 60
    errors
}

# zone.db
$ORIGIN <SERVICES_DOMAIN>.
$TTL 60
@   IN  SOA ns.<SERVICES_DOMAIN>. hostmaster.<SERVICES_DOMAIN>. 1 3600 600 86400 60
@   IN  NS  ns.<SERVICES_DOMAIN>.
ns  IN  A   10.100.0.1
@   IN  A   10.100.0.1
*   IN  A   10.100.0.1
```

- **`bind 10.100.0.1`** makes CoreDNS listen only on the tunnel IP. With
  `hostNetwork: true` that address is on `ra-amneziawg0` in srv0's netns; it is
  not an interface filter, so LAN reachability depends on routing/firewall and
  the public internet has no route to the private address.
- The zone is authoritative for `<SERVICES_DOMAIN>` and returns `10.100.0.1` for
  the apex, `ns`, and every subdomain (`*`). Thus `<app>.<SERVICES_DOMAIN>`
  resolves to srv0's tunnel IP where Traefik serves it on 443 with `edge-tls`;
  normal service URLs keep working.
- `forward . 127.0.0.53` sends other names to systemd-resolved's host loopback
  stub; `dnsPolicy: Default` + `hostNetwork: true` keeps the host resolver and
  loopback available, including for public names from full-tunnel clients.
  `cache 60` caches answers; `errors` logs DNS errors.
- Init container `wait-for-amneziawg` waits until `ip -4 addr show
  ra-amneziawg0` contains `10.100.0.1` so CoreDNS never binds before the
  interface exists. `coredns` drops `ALL`, adds only `NET_BIND_SERVICE`, has no
  service account token, uses `Recreate`, the `external-exposed` node selector,
  and a `checksum/config` annotation.

## 6. Edge and app integration

### vps0: public UDP port to the tunnel

`targets/vps0/compose/files/public-exposure/forwards.conf` maps public UDP
51820 to the tunnel target:

```text
udp 51820  10.99.0.2 51830   masq  # remote-access-amneziawg user VPN
```

`apply-forwards.sh up` installs DNAT for UDP 51820 → `10.99.0.2:51830`,
direction-scoped FORWARD accepts for UDP 51830, and POSTROUTING MASQUERADE to
`10.99.0.1` on `pubexp-server0`. `masq` is essential: without it srv0 would see
the client's public IP as the UDP source and reply directly out its default
route, and the client would see the wrong reply endpoint. With MASQUERADE srv0
replies to `10.99.0.1` through `pubexp-client0`, and vps0 conntrack reverses
the rewrites to return the response from vps0:51820. See
[Public-exposure tunnel](public-exposure-tunnel.md#the-one-sentence-version)
for the outer tunnel. On srv0, `client-entrypoint.sh` adds raw
`INPUT`/`FORWARD` accepts on `pubexp-client0` (bypassing firewalld for the
runtime-created interface), so `10.99.0.2:51830` reaches the host-netns
AmneziaWG UDP socket.

### srv0: NetworkPolicies and `private-access`

The edge namespace's `allow-traefik-ingress` policy in
`targets/srv0/k3s-base/templates/namespaces.yaml` includes:

```yaml
- from:
    - ipBlock:
        cidr: 10.100.0.0/24
  ports:
    - protocol: TCP
      port: 80
    - protocol: TCP
      port: 443
```

VPN clients can reach Traefik on 80 and 443. Port 8443 is deliberately excluded
for LAN/VPN sources: it is `websecure-proxy`, the public-exposure listener
expecting PROXY protocol from `10.99.0.1`. (Cluster pods from any namespace are
also allowed on 8443 by the first `allow-traefik-ingress` rule.)
`private-access` in `targets/srv0/k3s-edge/templates/edge-middlewares.yaml`
sets `ipAllowList.sourceRange` to `<LAN_CIDR>` and `10.100.0.0/24` (commented
"remote-access AmneziaWG clients").

Route placement nuance: `edge-routes.yaml` sets entrypoints per host
`IngressRoute`. Only `exposure: private` hosts omit `websecure-proxy` and exist
on `websecure` (443) alone; `exposure: public` hosts attach both `websecure`
and `websecure-proxy` (unless bootstrap mode is on). Marking a single rule
`private: true` does **not** change entrypoints — it only prepends
`private-access` to that rule, so a `private: true` rule on a public host (for
example `data`'s `/api/notify`) is reachable on both listeners but 403s for
sources outside LAN/VPN. A private host missing from 8443 returns 404 there,
not 403. `edge-tls` is one exact-SAN certificate used on both secure listeners,
so VPN clients on 443 get matching TLS; public hosts share their route map
across both listeners (with `private: true` rules still gated by
`private-access`), while `exposure: private` hosts exist only on 443.

| Destination from VPN client | NAT rule | Source seen by receiver | Why |
|---|---|---|---|
| Pod/service CIDRs (`10.42.0.0/16`, `10.43.0.0/16`) | `RETURN` | Real `10.100.0.x` | Cluster routes replies back via `ra-amneziawg0`; preserves client identity for policies, `private-access`, logs, and CrowdSec/rate limits |
| LAN (`<LAN_CIDR>`) or internet | `MASQUERADE` on `! -o ra-amneziawg0` | srv0's outgoing LAN/WAN IP | LAN devices/upstream routers have no route to `10.100.0.0/24`; replies must return to srv0 and conntrack |

## 7. End-to-end examples

Both assume the client imported its profile and the VPN and DNS pods are up.
The client's outer UDP traffic to `<vps0-host>:51820` always traverses the vps0
DNAT + public-exposure tunnel + srv0 `:51830` hop; only the inner payload
differs.

### A. VPN client opens a private app URL

Example: `https://<app>.<SERVICES_DOMAIN>/` where `<app>` is `exposure:
private`.

1. **Tunnel up**: the client handshakes with `<vps0-host>:51820`; vps0 DNATs
   to `10.99.0.2:51830` with MASQUERADE; the public-exposure tunnel carries it
   to srv0; `amneziawg-go` decrypts it on `ra-amneziawg0`. The client gets
   `10.100.0.x/32`; `AllowedIPs = 0.0.0.0/0` routes all traffic into the VPN,
   and `PersistentKeepalive = 25` keeps its outer NAT mapping alive.
2. **DNS**: the OS queries `10.100.0.1:53` through the tunnel; host-netns
   CoreDNS matches the wildcard zone and answers `10.100.0.1` (TTL 60).
3. **Connect to Traefik**: TCP to `10.100.0.1:443` arrives from `10.100.0.x`.
   HostPort DNAT rewrites the destination to the Traefik pod; `RETURN` for the
   pod CIDR preserves source `10.100.0.x`; raw FORWARD accepts and edge
   NetworkPolicy `ipBlock 10.100.0.0/24` allow it.
4. **TLS/route/middleware**: Traefik terminates `edge-tls`, matches the host's
   `IngressRoute` on `websecure`, and runs middlewares. The private route's
   `private-access` allows `<LAN_CIDR>` + `10.100.0.0/24`; other middlewares
   (for example Authelia/CrowdSec) apply, then Traefik proxies to the app.
5. **Response**: app → Traefik → host netns; conntrack reverses hostPort DNAT
   so the client sees `10.100.0.1:443`; the reply to `10.100.0.x` routes into
   `ra-amneziawg0`, is encrypted, crosses the public-exposure tunnel to vps0
   (reversing DNAT/MASQ), and reaches the client. See
   [Public-exposure tunnel](public-exposure-tunnel.md) for that outer tunnel.

### B. Full-tunnel internet traffic

Client opens `https://example.com/`:

1. **DNS**: resolver `10.100.0.1` gets the query through the tunnel;
   `example.com` is outside `<SERVICES_DOMAIN>`, so CoreDNS forwards to
   `127.0.0.53` and returns the public IP.
2. **Client → srv0**: `AllowedIPs = 0.0.0.0/0` sends the TCP packet into the
   tunnel. Outer UDP goes to `<vps0-host>:51820`, is DNATed and masqueraded
   across the public-exposure tunnel to srv0 `:51830`, and decrypts on
   `ra-amneziawg0` with source `10.100.0.x`.
3. **srv0 forwarding/NAT**: the destination is LAN or internet (not pod/service
   CIDRs), so neither `RETURN` matches; POSTROUTING matches
   `-s 10.100.0.0/24 ! -o ra-amneziawg0 -j MASQUERADE`, rewriting source to
   srv0's outgoing LAN/WAN IP. FORWARD accepts let it pass Docker's default
   forward policy (firewalld/ufw trust the VPN subnet), and srv0 sends it out
   its own upstream.
4. **Return**: the reply reaches srv0's WAN/LAN; conntrack restores destination
   `10.100.0.x`, srv0 routes it into `ra-amneziawg0`, and AmneziaWG encrypts it
   to peer endpoint `10.99.0.1` on the public-exposure tunnel. vps0 reverses
   DNAT/MASQ and delivers UDP from public port 51820 to the client.

Internet traffic leaves through srv0's own upstream, not vps0's; vps0 is the
UDP relay that makes the VPN reachable in the first place.

## 8. `conn-notify`

`conn-notify` is the sidecar in the `remote-access-amneziawg` pod. It notifies
ntfy when a VPN device comes online and does not carry traffic.
`docs/README.md` says **Keep it** (it gives visibility into client
connections).

`ra-amneziawg-notify.sh` shares `/var/run/amneziawg` with the server and runs
`awg show ra-amneziawg0 dump` every 30 seconds over the userspace UAPI socket,
retrying if the interface/socket is not ready. A peer is "online" when its
latest handshake timestamp is within `ONLINE_SECS=240` seconds (clients'
`PersistentKeepalive = 25` keeps handshakes fresh while active). State is
primed on startup: unknown peers record their current status without notifying,
so a pod restart while a client is connected does not re-alert. On an offline →
online transition, with a per-peer `COOLDOWN_SECS=600` cooldown, it resolves
the peer name from the `# <client>` comment before that `PublicKey` in
`/wg/ra-amneziawg0.conf` (fallback `unknown`) and POSTs with `wget`:

```text
POST $NTFY_URL/$NTFY_TOPIC   (Title: AmneziaWG on srv0, Body: <peer> connected.)
Authorization: Bearer $NTFY_TOKEN
```

Deployment env: `NTFY_URL=http://ntfy.base.svc.cluster.local:3000`
(`ClusterFirstWithHostNet` resolves it), `NTFY_TOPIC=srv0_services_vpn`, and
`NTFY_TOKEN` from Secret `remote-access-amneziawg-ntfy-token` key `token`
(write-only). The `service` account has `write-only` access to `*`, so the
token can publish to any topic but cannot read/subscribe to any topic
(including its own). Note a policy discrepancy: `base` ntfy's
`allow-notification-ingress` declares a `podSelector` for
`app: remote-access-amneziawg` without a `namespaceSelector`, so as written it
matches only `base`-namespace pods while the Deployment lives in
`PLATFORM_NAMESPACE` (default `platform`) with `hostNetwork: true`. If
`conn-notify` alerts are missing, check live ingress enforcement; hostNetwork
pods also bypass CNI NetworkPolicies. On publish failure the script logs
`notify: publish failed for <name>` and then still prints
`notify: <name> connected.` (misleading); the VPN path is unaffected.

## 9. Inspecting and debugging (read-only)

Use the real namespace (default `platform`); commands avoid printing keys.

```bash
NS=<platform-namespace>; POD=deploy/remote-access-amneziawg
kubectl -n "$NS" get deploy,pods -o wide | grep remote-access
kubectl -n "$NS" logs $POD -c keygen
kubectl -n "$NS" logs $POD -c amneziawg --tail=100
kubectl -n "$NS" logs $POD -c conn-notify --tail=100
kubectl -n "$NS" logs deploy/remote-access-dns -c wait-for-amneziawg
kubectl -n "$NS" logs deploy/remote-access-dns -c coredns --tail=100
kubectl -n "$NS" get configmap remote-access-dns -o yaml
# Host interface/route state (hostNetwork pod creates it in srv0's netns)
ip -4 addr show ra-amneziawg0
ip route | grep 10.100
# Peers via the shared UAPI socket; list files without printing contents
kubectl -n "$NS" exec $POD -c amneziawg -- awg show ra-amneziawg0
kubectl -n "$NS" exec $POD -c amneziawg -- awg show ra-amneziawg0 dump
kubectl -n "$NS" exec $POD -c amneziawg -- ls -l /wg
# srv0 host rules/listeners, then vps0 relay rules/logs
sudo iptables -t nat -S POSTROUTING | grep 10.100.0.0/24
sudo iptables -S FORWARD | grep 10.100.0.0/24
sudo iptables -t nat -S
sudo ss -lunp | grep -E ':53|:51830'
sudo iptables -t nat -S PREROUTING | grep 51820   # on vps0
sudo iptables -t nat -S POSTROUTING | grep 51830  # on vps0
sudo iptables -S FORWARD | grep 51830             # on vps0
sudo docker logs public-exposure-server-wg --tail=100
```

Expected: on srv0, two pod/service `RETURN` rules, the `! -o ra-amneziawg0`
MASQUERADE rule, and two subnet FORWARD accepts; on vps0, UDP 51820 DNAT, the
UDP 51830 FORWARD pair, and UDP 51830 POSTROUTING MASQUERADE. In `awg show`,
check address/MTU, a recent handshake, peer `allowed ips` `10.100.0.x/32`, and
increasing transfer counters. If a peer never appears in the handshake list,
the problem is before AmneziaWG (endpoint, vps0 relay, firewall, or a
key/obfuscation mismatch). Client profile and DNS checks (on an unlocked host;
never paste full profiles):

```bash
# Script currently hardcodes "-n base"; bypass with kubectl -n <platform-ns> if needed
bash scripts/remote-access-client.sh <client>
grep -E '^(Address|DNS|MTU|Endpoint|AllowedIPs|PersistentKeepalive|Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5]|ContentPaddingAddition)[[:space:]]*=' \
  config/<host>/remote-access/<client>.conf
dig @10.100.0.1 <app>.<SERVICES_DOMAIN> A
dig @10.100.0.1 example.com A
```

### Common failure modes and things that break if changed

| Symptom | Likely cause / check | Do not change accidentally |
|---|---|---|
| Handshake times out; no recent handshake in `awg show` | Wrong/stale client `Endpoint`; vps0 forwarding line edited or container not restarted; public-exposure tunnel down; pod down; PSK/obfuscation mismatch | The `udp 51820 10.99.0.2 51830 masq` line and its `masq`; endpoint must match client profiles |
| Handshake works but service URLs don't resolve | Client DNS not `10.100.0.1`; `remote-access-dns` init waiting for `ra-amneziawg0`; Corefile/zone edited | `bind 10.100.0.1` (tunnel-only), wildcard `*` answer, `wait-for-amneziawg` |
| Private app HTTPS returns 403 | `private-access` missing `10.100.0.0/24` (a `private: true` rule on a public host returns 403 from outside LAN/VPN; an `exposure: private` host is absent from 8443 and returns 404 there) | `private-access` ranges, private route placement (`exposure: private` omits 8443; `private: true` only gates the rule) |
| Cluster works but LAN/internet broken | MASQUERADE or FORWARD accepts removed/reordered; firewalld/ufw trust removed | `MASQUERADE` on `! -o ra-amneziawg0`; FORWARD accepts; `10.100.0.0/24` trust in `k3s-node-prep.sh` |
| LAN/internet works but Traefik sees srv0's outgoing address instead of `10.100.0.x` | Pod/service RETURN rules removed or placed after MASQUERADE, so srv0's catch-all MASQUERADE rewrites the client source | Keep both RETURN rules before the catch-all MASQUERADE |
| HTTPS connects but large responses hang | MTU raised above nested path budget | Keep `MTU = 1180` on server/clients; outer public-exposure stays 1280 |
| Pod stuck; DNS never starts; or old/new pod fight | Keygen/PVC/SELinux issue, `ra-amneziawg0` absent; `Recreate` changed or pod off exposed node/host network | `spc_t`/`s0`, `NET_ADMIN` only on server, `Recreate`, `hostNetwork: true`, exposed node selector |
| New/changed client profile missing or stale | Keygen early-exits when server config exists; client list/endpoint change not applied | Deleting `ra-amneziawg0.conf` on the PVC (containers mount `/wg` read-only; keygen reruns only on a new pod) rotates every key/profile; do only for deliberate rotation |
| `conn-notify` silent | ntfy DNS/NetworkPolicy/token issue; interface dump failing | Keep the sidecar and its socket mount; architecture says "Keep it" |

Other invariants: changing `10.100.0.0/24` requires coordinated updates in
keygen/start scripts, edge `allow-traefik-ingress`, `private-access`,
`k3s-node-prep.sh` trust, and CoreDNS bind/zone. Hand-editing obfuscation on
one side breaks the handshake. Keep `/exports/remote-access` narrow (`LAN_CIDR`
+ pod CIDR; never `*`), do not touch `~/infra_state/`, and remember changing a
static PV's share requires stopping the workload and recreating the PV/PVC.

## 10. Where the moving parts live

| Concern | File |
|---|---|
| PV/PVC, scripts ConfigMap, ntfy Secret, AmneziaWG Deployment, DNS ConfigMap/Deployment | `targets/srv0/k3s-base/templates/vpn.yaml` |
| Keygen, start/NAT/cleanup, and conn-notify scripts | `targets/srv0/k3s-base/files/ra-amneziawg-{keygen,start,notify}.sh` |
| Default `PLATFORM_NAMESPACE`; endpoint/client-list placeholders | `targets/srv0/k3s-base/values.yaml`, `targets/srv0/config_template/values.yaml` |
| `/exports/remote-access` `no_root_squash` export and host path | `targets/srv0/k3s-base/templates/nfs-server.yaml` |
| Client profile fetch script | `scripts/remote-access-client.sh` |
| srv0 firewall trusted CIDRs / ufw rules | `scripts/k3s-node-prep.sh` |
| UDP 51820 → 51830 mapping/`masq`, DNAT/FORWARD/MASQUERADE | `targets/vps0/compose/files/public-exposure/{forwards.conf,apply-forwards.sh}` |
| srv0 public-exposure tunnel startup and raw firewall accepts | `targets/srv0/compose/files/public-exposure/client-entrypoint.sh` |
| Traefik listeners/hostPorts and `websecure-proxy` trust | `targets/srv0/k3s-base/templates/traefik.yaml` |
| Edge `allow-traefik-ingress` `ipBlock` for VPN subnet | `targets/srv0/k3s-base/templates/namespaces.yaml` |
| `private-access` allowlist and private/public route placement | `targets/srv0/k3s-edge/templates/{edge-middlewares,edge-routes}.yaml` |
| ntfy ingress rule for `conn-notify` | `targets/srv0/k3s-base/templates/ntfy.yaml` |
| Design summaries | `docs/README.md#remote-access-vpn`, `docs/reference/platform.md#edge-and-routing`, `docs/deep-dives/public-exposure-tunnel.md` |
