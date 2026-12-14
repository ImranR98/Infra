# Infra

The IaC system for my homelab and other devices.

Targets, request paths, and design goals: [Architecture](docs/architecture.md).

<p align="center">
  <img src="./architecture.svg" alt="Infra architecture overview" width="800"/>
</p>

Docs:

- [Architecture](docs/architecture.md) — targets, request paths, tunnels
- [Public-exposure tunnel](docs/public-exposure-tunnel.md) — vps0↔srv0 WireGuard walkthrough, routing, NAT rules, reliability
- [Platform](docs/platform.md) — K3s, storage, networking, hardware, resources
- [Operations](docs/operations.md) — deploy, updates, backups, alerts, scripts
- [Configuration](docs/configuration.md) — config, secrets, host facts
- [Apps](docs/apps.md) — app patterns and special cases
- [Security](docs/security.md) — accepted risks and reviewed controls

Rulebook: [AGENTS.md](AGENTS.md). First boot and deploy:
[Operations](docs/operations.md#first-boot).

Note that while LLMs are used in development, the LLM isn't the one putting its data
on the line. [It is just a tool](https://www.normaltech.ai/p/ai-as-normal-technology)
and is used like one.
