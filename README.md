# Infra

The IaC system for my homelab and other devices.

Documentation: **start with [docs/README.md](docs/README.md)** for the system
overview, architecture, request paths, repository conventions, and the map of
deep dives and reference pages.

<p align="center">
  <img src="./architecture.svg" alt="Infra architecture overview" width="800"/>
</p>

Rulebook: [AGENTS.md](AGENTS.md). First boot and deploy:
[Operations](docs/reference/operations.md#first-boot).

Note that while LLMs are used in development, the LLM isn't the one putting its data
on the line. [It is just a tool](https://www.normaltech.ai/p/ai-as-normal-technology)
and is used like one.
