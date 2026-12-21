# Infra

The IaC system for my homelab and other devices.

Documentation: **start with [docs/README.md](docs/README.md)**. New readers should
follow the numbered guided tour there for the system overview, request paths, deploy
flow, and the decisions behind the design. Task recipes live under
[docs/how-to](docs/how-to/README.md), lookup tables under
[docs/reference](docs/reference/platform.md), and lessons under
[docs/decisions](docs/decisions/README.md).

<p align="center">
  <img src="./architecture.svg" alt="Infra architecture overview" width="800"/>
</p>

Rulebook: [AGENTS.md](AGENTS.md). First boot and deploy:
[First boot](docs/how-to/first-boot.md) and [Deploy and verify](docs/how-to/deploy.md).

Note that while LLMs are used in development, the LLM isn't the one putting its data
on the line. [It is just a tool](https://www.normaltech.ai/p/ai-as-normal-technology)
and is used like one.
