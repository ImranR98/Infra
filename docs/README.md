# Documentation

Start here. This repository describes and runs a multi-machine homelab. The
short version: **vps0 is the public front door, srv0 is the private home server,
and the other targets are small Compose satellites.** See the diagrams and
glossary in [Start here](guide/00-start-here.md).

## Guided tour

Read these in order. They explain the system in plain English, including why it
is built this way and what was learned along the way. Each chapter links to the
next one.

| Step | Chapter | What it covers |
|---|---|---|
| 0 | [Start here](guide/00-start-here.md) | Targets, request paths, core ideas, how to read these docs |
| 1 | [Repo, config, and deploy](guide/01-repo-config-and-deploy.md) | Layout, config/secrets, validation, Helm and Compose deploys, updates |
| 2 | [Platform, workloads, and apps](guide/02-platform-workloads-and-apps.md) | K3s, namespaces, security baselines, resources, microVMs, app contracts |
| 3 | [Storage and backups](guide/03-storage-and-backups.md) | Volumes, NFS ownership, snapshots, Syncthing, restore |
| 4 | [Network and egress](guide/04-network-and-egress.md) | Firewalls, NetworkPolicies, egress boundaries, Squid proxy |
| 5 | [Tunnels and remote access](guide/05-tunnels-and-remote-access.md) | Public-exposure WireGuard tunnel, AmneziaWG VPN, watchdogs |
| 6 | [Edge, TLS, and auth](guide/06-edge-tls-and-auth.md) | Both Traefik edges, `edge.routes`, certificates, Authelia, CrowdSec |
| 7 | [Observability and alerting](guide/07-observability-and-alerting.md) | Metrics, logs, Grafana alerts, ntfy, logtfy, Falco |
| 8 | [Security and lessons](guide/08-security-and-lessons.md) | Trust boundaries, accepted risks, and how the design learned |

If you are new, read the guided tour front to back. You do not need to read
every reference table or how-to to understand the stack.

## Do a task

- [How-to index](how-to/README.md) — first boot, deploy, add an app, publish a route, backups, troubleshooting, updates

## Look things up

- [Glossary](glossary.md) — plain-English definitions of terms and acronyms
- [Platform reference](reference/platform.md) — cluster, namespaces, resources, hardware, Compose
- [Edge reference](reference/edge.md) — listeners, routes, TLS, middleware, CrowdSec
- [Network reference](reference/network.md) — policies, proxy modes, ACL groups, inspection
- [Access reference](reference/access.md) — tunnel peers, port forwards, VPN rules and DNS
- [Storage reference](reference/storage.md) — storage classes, PVC labels, NFS exports
- [Observability reference](reference/observability.md) — collectors, alert groups, ntfy/logtfy/Falco
- [Apps reference](reference/apps.md) — app patterns and special contracts
- [Security reference](reference/security.md) — accepted risks and reviewed controls
- [Scripts reference](reference/scripts.md) — what each script does and where to run it

Target-local notes: [srv0](../targets/srv0/README.md) and
[vps0 Compose](../targets/vps0/compose/README.md).

## Decisions and lessons

[Decision index](decisions/README.md) records the important design choices,
what alternatives failed, and when to revisit them. They are ordered to match
the guided tour, and each chapter links to the decisions behind it.

## Repo conventions

Committed files describe structure; real values and secrets live in
gitignored `config/`. `targets/srv0/config_template/values.yaml` owns every
deployment-configurable key for the single `srv0` release, while
`targets/srv0/chart/values.yaml` owns committed chart structure such as
`edge.routes` and upstream subchart defaults. See [AGENTS.md](../AGENTS.md#layout-conventions)
for the full layout rules and [Deploy and config](guide/01-repo-config-and-deploy.md)
for how the flow works.

Placeholders use angle brackets and `UPPER_SNAKE_CASE`, e.g.
`<SERVICES_DOMAIN>`, `<LAN_CIDR>`, `<VPS0_HOST>`. Never put real domains, IPs,
usernames, or home paths in committed files. Literal notation such as
`<no value>` or AmneziaWG protocol markers is not a placeholder.
