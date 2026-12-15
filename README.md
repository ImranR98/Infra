# Infra

The IaC system for my homelab and other devices.

Documentation: **start with [docs/README.md](docs/README.md)** for the system
overview, architecture, request paths, and the map of deep dives and reference
pages.

<p align="center">
  <img src="./architecture.svg" alt="Infra architecture overview" width="800"/>
</p>

Deep dives (beginner-friendly walkthroughs):

- [Public-exposure tunnel](docs/deep-dives/public-exposure-tunnel.md) — vps0↔srv0 WireGuard tunnel, routing, NAT rules, reliability
- [Remote-access VPN](docs/deep-dives/remote-access-vpn.md) — AmneziaWG server, clients, DNS, tunneling, notifications
- [Edge routing and authentication](docs/deep-dives/edge-and-auth.md) — Traefik, routes, TLS/ACME, Authelia, CrowdSec, geoblock
- [Network policies and egress](docs/deep-dives/network-policies-and-egress.md) — CNI, NetworkPolicies, host firewalls, Squid egress proxy
- [Storage and backups](docs/deep-dives/storage-and-backups.md) — NFS, PV/PVCs, ownership, snapshots, restore drills
- [Deploy and config flow](docs/deep-dives/deploy-and-config-flow.md) — config/secrets, validation, Helm/Compose deploys, Renovate
- [Observability and alerting](docs/deep-dives/observability-and-alerting.md) — metrics, logs, Grafana alerting, ntfy, logtfy, Falco

Reference:

- [Platform](docs/reference/platform.md) — K3s, storage, networking, hardware, resources
- [Operations](docs/reference/operations.md) — deploy, updates, backups, alerts, scripts
- [Apps](docs/reference/apps.md) — app patterns and special cases
- [Security](docs/reference/security.md) — accepted risks and reviewed controls

Rulebook: [AGENTS.md](AGENTS.md). First boot and deploy:
[Operations](docs/reference/operations.md#first-boot).

Note that while LLMs are used in development, the LLM isn't the one putting its data
on the line. [It is just a tool](https://www.normaltech.ai/p/ai-as-normal-technology)
and is used like one.
