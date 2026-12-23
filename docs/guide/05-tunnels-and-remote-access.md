# Tunnels and remote access

**Goal of this chapter:** understand how public traffic reaches the private home
server and how a laptop joins the home network over VPN. **Time:** about 7
minutes.

## The public-exposure tunnel

`srv0` has no stable public inbound address, so it opens an encrypted WireGuard
connection *out* to `vps0`. `vps0` receives public HTTPS for `home.*` hostnames
and passes the raw TLS connection through that tunnel to `srv0`'s own Traefik.

```text
Browser ──HTTPS──► vps0 Traefik :443
                       │ HostSNI(home.*): raw TLS passthrough + PROXY protocol
                       ▼
                vps0 host NAT/SNAT -> public-exposure-server-wg
                       │ WireGuard 10.99.0.1 ↔ 10.99.0.2 (host peer)
                       ▼
                public-exposure-client-wg on srv0
                       │ 10.99.0.1 -> 10.99.0.2:8443
                       ▼
                srv0 Traefik websecure-proxy -> app
```

Why WireGuard is used: it is a virtual network interface plus encryption. Each
side has a key pair; `AllowedIPs` acts as both a route list and a source-IP
allowlist. `srv0` dials the hub with keepalive, so a changing home IP/NAT still
works. MTU 1280 is deliberate: nested encapsulation and upstream path overhead
would otherwise cause silent stalls on large responses; both the hub and `srv0`
client configs pin it. TCP MSS clamping is installed by the public-exposure
scripts (not by the inner VPN scripts). Do not raise the MTU without
re-measuring.

### The two containers

- On `vps0`: `public-exposure-server-wg` runs with host networking and
  `NET_ADMIN`, creates `pubexp-server0` (`10.99.0.1/32`), and applies port
  DNAT/MSS rules from `targets/vps0/compose/files/public-exposure/forwards.conf`.
- On `srv0`: `public-exposure-client-wg` is a Compose sidecar, deliberately
  outside K3s so it can keep running during a K3s outage. It creates
  `pubexp-client0` (`10.99.0.2/32`) and installs the client-side forwarding
  rules.

The hub also has peers for qBittorrent (`10.99.0.3`, real peer IP preserved) and
the initramfs preboot client (`10.99.0.4`, used for remote LUKS unlock). Its
forward table maps:

- `tcp 8887` → preboot SSH (masqueraded),
- `tcp/udp 56881` → qBittorrent peers (no masquerade),
- `udp 51820` → `srv0:51830` remote-access VPN (masqueraded).

`public-exposure-keygen.sh` generates keys/configs under gitignored `config/`.
`--force` rotates every peer key and breaks existing clients until redeployed.
See [Access reference](../reference/access.md) for the full table.

### Reliability and preboot

The hub runs a watcher (`public-exposure-watch`) that notices the preboot peer
coming online; `srv0`'s client has `tunnel-watch.sh` to detect a dead path
through CGNAT. Because preboot happens while `srv0`/self-hosted ntfy is down,
the preboot alert goes directly to the public **`ntfy.sh` fallback topic**
`<NTFY_FALLBACK_PREFIX>logtfy` (Vector on vps0). Keep these notifications; they
are not noise.

The preboot module is installed on `srv0` by `scripts/preboot.sh
public-exposure` (or `crypt-ssh` for LAN-only dropbear) and uses its own
`pre0` key. Its generated config does not currently set an `MTU` line; the
context is a small initramfs SSH session. If changing tunnel MTU assumptions,
check the preboot peer separately.

## Remote-access VPN

AmneziaWG gives user devices a `10.100.0.x` address on `srv0`, reached through
the public-exposure tunnel:

```text
Client (10.100.0.2, DNS 10.100.0.1, MTU 1180)
  │ UDP to vps0:51820
  ▼
vps0 hub DNAT -> 10.99.0.2:51830 (masqueraded)
  ▼
srv0 ra-amneziawg0 (10.100.0.1/24) in a hostNetwork pod
  ├─ VPN DNS pod at 10.100.0.1:53
  ├─ srv0 Traefik :443 (LAN/VPN routes)
  └─ cluster apps/pods with real 10.100.0.x source preserved
```

### Server lifecycle and storage

The VPN server and DNS pod live in `platform` in
`targets/srv0/chart/templates/base/services/vpn.yaml`. Keys/profiles live on a
static PV/PVC backed by the dedicated `/remote-access` NFS export; that export
is one of the five reviewed `no_root_squash` exceptions because the keygen/start
path runs as root. The chart comment describes the PVC as auto-backup, but the
actual PVC template currently has no `auto-backup` label; verify before relying
on it being backed up.

An init container runs an idempotent keygen: existing keys are kept, new
clients get the next `clientN` profile, and server/client configs are rendered.
The AmneziaWG container starts the interface in the pod's host network, adds
NAT/FORWARD rules, and starts the DNS pod only after `ra-amneziawg0` exists.

Fetch a client profile with `scripts/remote-access-client.sh <CLIENT>` using
an unlocked kubeconfig. The script copies the profile from the pod; it does
**not** validate the contents. Check/import the file with your VPN client and
keep it mode `0600`. The default output lands under gitignored `config/`.
Fetching a profile is separate from revoking a client; change the configured
client list/keygen state on the server and redeploy to revoke one.

### Host networking, NAT, and firewall

The VPN pod uses `hostNetwork: true`, creates `ra-amneziawg0` (`10.100.0.1/24`,
MTU 1180), listens on UDP 51830, and installs:

- `RETURN` rules before NAT so traffic to pod/service CIDRs keeps its real
  `10.100.0.x` source (so policies, logs, CrowdSec, and `private-access` see the
  client);
- `MASQUERADE` on other outgoing traffic (LAN/internet devices have no route
  back to `10.100.0.0/24`);
- `FORWARD` accepts for the VPN subnet.

`scripts/k3s-node-prep.sh` trusts `10.100.0.0/24` in the host firewall so
Traefik hostPorts accept VPN clients. Changing the subnet requires coordinated
changes in the k3s prep script, VPN templates, edge policies, and DNS.

### DNS, edge, and notifications

The DNS pod is CoreDNS on `10.100.0.1:53`, bound only to the tunnel IP. Its
authoritative wildcard zone answers `*.<SERVICES_DOMAIN>` with `10.100.0.1`,
so normal app URLs work over VPN; other names forward upstream. Clients must
use `DNS = 10.100.0.1` in their profile.

Traffic to `srv0` Traefik uses the same `websecure` listener as LAN. Private
app routes (`exposure: private`) are attached only to `websecure` and carry
`private-access` (LAN CIDR + VPN subnet); public routes on a public host can
set `private: true` on a path rule to add the same allowlist. The tunnel hub's
`10.99.0.1` is allowed into `websecure-proxy` only.

A `conn-notify` sidecar watches AmneziaWG handshakes and posts connection
notifications to ntfy; it primes state on start and applies a per-peer cooldown
to avoid flapping alerts. Keep these notifications enabled.

## Troubleshooting pointers

- **Handshake works, service URL doesn't resolve:** check client DNS is
  `10.100.0.1`, the DNS pod is running and bound to the tunnel IP, and the
  wildcard zone exists.
- **Private app returns 403:** the route's `private-access` ranges or listener
  placement are wrong.
- **LAN/internet broken over VPN:** NAT/FORWARD rules or firewall trust were
  removed/reordered.
- **Tunnel down after VPS IP change:** re-run key generation without `--force`
  and redeploy the hub config.
- **Full inspection commands:** [Access reference](../reference/access.md) and
  [Inspect and troubleshoot](../how-to/inspect-and-troubleshoot.md).

### Why it is built this way

- **Two Traefik instances:** `vps0` owns public certificates and public apps;
  `srv0` owns `home.*` certificates and its own policies, so LAN/VPN access
  keeps working if `vps0` changes. See
  [decision 0005](../decisions/0005-two-traefik-edges.md).
- **Public-exposure tunnel:** outbound-only WireGuard avoids exposing `srv0`
  directly to the internet, while keeping the tunnel process outside K3s so a
  cluster outage does not cut off remote access.
- **MTU 1280 and notifications:** chosen after real encapsulation/path issues;
  see [decision 0017](../decisions/0017-public-exposure-mtu-and-notifications.md).

---

**Previous:** [Network and egress](04-network-and-egress.md) · **Next:** [Edge, TLS, and auth](06-edge-tls-and-auth.md)
