# Start here

New to this repo? This chapter gives you the mental model. Read it first, then
follow the **Next** link at the bottom.

**Goal of this chapter:** know what machines exist, how requests reach apps,
and what the rest of the documentation covers. **Time:** about 5 minutes.

## What this repo is

This is the infrastructure-as-code checkout for a small homelab. It describes
where each machine's services run, how they are configured, and how they are
exposed to the internet or reached privately.

```text
Internet
  │  HTTPS
  ▼
┌──────────────────── vps0 (public VPS) ─────────────────────┐
│ Traefik public edge + Let's Encrypt certs + Authelia/      │
│ CrowdSec/geoblock                                          │
│   ├─ vps0 apps (Plausible, Send, Shlink, Uptime Kuma, ...) │
│   └─ home.<SERVICES_DOMAIN> raw TLS passthrough           │
└──────────────────────┬─────────────────────────────────────┘
                       │ public-exposure WireGuard tunnel
                       │ 10.99.0.1 ↔ 10.99.0.2
                       ▼
┌──────────────────── srv0 (private home server) ────────────┐
│ K3s cluster: Traefik edge, cert-manager, Authelia/CrowdSec │
│ apps, storage, observability, backups, NFS                 │
│   └─ srv0 apps and dashboards                              │
└────────────────────────────────────────────────────────────┘

Remote laptop ──AmneziaWG VPN──► srv0 :443 (LAN/VPN routes)

Satellites: bigpc / pc run local llama.cpp; rpi streams a camera
```

The short version: **`vps0` owns the public IP and only terminates TLS for
apps it runs itself. `srv0` is not directly reachable from the internet; it
receives `home.*` HTTPS through an encrypted outbound tunnel and still owns
its own certificate, routing, and auth policy.**

## Targets

| Target | Role | Orchestrator |
|---|---|---|
| `srv0` | Main server: K3s cluster, shared storage, observability, most long-lived apps | K3s + Compose sidecar for the public-exposure client |
| `vps0` | Public VPS: edge, public apps, public-exposure hub | Compose |
| `bigpc` | Gaming PC: local llama.cpp (ROCm) and D4TA archive agent | Compose |
| `pc` | Laptop: local llama.cpp (Intel SYCL) | Compose |
| `rpi` | Raspberry Pi 400: camera stream feeding the NVR | Compose |

Other Kubernetes nodes may exist but are not shown; see [Platform
reference: multi-node](../reference/platform.md#multi-node).

## The four paths that matter

**1. A public app on `srv0`** (for example `home.<SERVICES_DOMAIN>`):

1. Internet request reaches `vps0` Traefik on `:443`.
2. `vps0` TLS-passes `home.*` traffic through the public-exposure WireGuard
   tunnel to `srv0`'s `websecure-proxy` listener on `:8443`.
3. `srv0` Traefik terminates TLS with its own `edge-tls` certificate, applies
   security middlewares, and routes to the app Service.

**2. A public app that runs on `vps0`:**

`vps0` Traefik terminates TLS and applies its own Authelia/CrowdSec/geoblock
stack before reaching the container. Private hosts are never reachable through
the public listener.

**3. LAN or VPN access to `srv0`:**

A client on the LAN or connected to the remote-access AmneziaWG VPN reaches
`srv0` Traefik on `:443`. Private routes exist only on this listener and
require the LAN/VPN allowlist middleware.

**4. A change or deployment:**

Committed manifests, charts, scripts, and Compose files describe structure.
Real values live in gitignored `config/`. `srv0` is deployed with Helm; Compose
targets converge through a systemd unit. Validation and CI check changes
before they reach either.

## Core ideas you will see again

- **No build step, declarative infrastructure:** change the repo, fill config,
  deploy. The only image built here is the NFS server.
- **One public edge, one private origin:** public traffic can be cut off at
  `vps0`; `srv0` remains independently reachable on LAN/VPN.
- **Security in layers:** auth and edge controls, NetworkPolicies, a strict
  egress proxy, non-root pod baselines, and microVMs for selected apps.
- **Reversibility through documentation:** important choices are recorded as
  short decisions in [Decisions](../decisions/README.md), especially when a
  specific failure or lesson prompted them.
- **Secrets never in Git:** real values stay in `config/`; committed templates
  contain placeholders only.

## How to read these docs

There are four kinds of pages:

- **Guided tour** (`docs/guide/`): read in order for the full mental model.
- **How-to** (`docs/how-to/`): task recipes to use when doing something.
- **Reference** (`docs/reference/`): stable tables and contracts to look up.
- **Decisions** (`docs/decisions/`): why a design is the way it is, what was
  learned, and when to revisit it.

Each guided chapter ends with a short "Why it is built this way" section and
links to the relevant decision records. You do not need to read all the lookup
tables to finish the tour.

New terms are defined in the [glossary](../glossary.md).

## Design goals

- Declarative infrastructure with minimal custom scripting.
- Security in depth: public-edge auth/IPS, NetworkPolicies, least privilege, and
  hardware access only through the device plugin.
- One public edge, one private origin, and out-of-band access that does not
  depend on K3s being healthy.
- Automated updates (Renovate) and automated, restore-tested backups.

### Why it is built this way

- **K3s on `srv0`, Compose elsewhere:** the main server needs Kubernetes
  routing/storage/policy features; satellites are simpler stacks, and the
  public-exposure client stays outside K3s so remote access survives a cluster
  outage. See [decision 0001](../decisions/0001-system-shape.md).
- **Two edges instead of one:** each host stays independently defensible; see
  [decision 0005](../decisions/0005-two-traefik-edges.md).

---

**Next:** [Repo, config, and deploy](01-repo-config-and-deploy.md)
