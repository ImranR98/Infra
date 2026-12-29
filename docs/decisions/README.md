# Decisions and lessons

Short records of choices that are easy to accidentally undo. They explain the
context, the decision, what was learned, and when to revisit it. Order matches
the [guided tour](../guide/00-start-here.md).

| ADR | Decision | Related chapter |
|---|---|---|
| [0001](0001-system-shape.md) | K3s on `srv0`, Compose satellites, and a Compose public-exposure sidecar | [Start here](../guide/00-start-here.md) |
| [0002](0002-local-push-deployment.md) | Local push deployment, no GitOps; verify async HelmCharts | [Repo and deploy](../guide/01-repo-config-and-deploy.md) |
| [0003](0003-gitignored-config-and-secrets.md) | Committed templates + gitignored config/secrets | [Repo and deploy](../guide/01-repo-config-and-deploy.md) |
| [0004](0004-upstream-charts-first.md) | Prefer upstream charts, with named exceptions | [Platform and apps](../guide/02-platform-workloads-and-apps.md) |
| [0005](0005-two-traefik-edges.md) | Separate public and private Traefik edges | [Edge and auth](../guide/06-edge-tls-and-auth.md) |
| [0006](0006-edge-namespace-and-namespaced-traefik.md) | Dedicated `edge` namespace and namespaced Traefik | [Edge and auth](../guide/06-edge-tls-and-auth.md) |
| [0007](0007-edge-routes-tls-and-traefik-crds.md) | One `edge.routes` map, exact-SAN TLS, IngressRoutes, CRD helper | [Edge and auth](../guide/06-edge-tls-and-auth.md) |
| [0008](0008-default-deny-egress-and-opt-in-proxy.md) | Default-deny egress, destination ingress boundary, opt-in proxy | [Network and egress](../guide/04-network-and-egress.md) |
| [0009](0009-authelia-dual-source.md) | Authelia access control split between charts and config | [Edge and auth](../guide/06-edge-tls-and-auth.md) |
| [0010](0010-d4ta-single-suite-and-proxy-modes.md) | D4TA stays one suite; strict/broad/direct proxy modes | [Platform and apps](../guide/02-platform-workloads-and-apps.md) |
| [0011](0011-storage-ownership-and-nfs-exceptions.md) | NFS ownership and reviewed dedicated exports (amended by 0026) | [Storage and backups](../guide/03-storage-and-backups.md) |
| [0012](0012-kata-microvm-boundary.md) | Kata microVMs for selected apps; runc for host-dependent workloads (amended by 0025) | [Platform and apps](../guide/02-platform-workloads-and-apps.md) |
| [0013](0013-d4ta-state-backups.md) | Label-driven D4TA State Backups, no separate backup stack | [Storage and backups](../guide/03-storage-and-backups.md) |
| [0014](0014-grafana-native-alerting.md) | Superseded by 0024; Grafana evaluates alerts and posts to ntfy | [Observability](../guide/07-observability-and-alerting.md) |
| [0015](0015-least-privilege-secret-readers.md) | No broad Secret-reading controllers | [Observability](../guide/07-observability-and-alerting.md) |
| [0016](0016-renovate-and-image-policy.md) | App updates can auto-merge; Infra updates stay manual | [Repo and deploy](../guide/01-repo-config-and-deploy.md) |
| [0017](0017-public-exposure-mtu-and-notifications.md) | Static 1280 MTU and deliberate VPN/tunnel notifications | [Tunnels and VPN](../guide/05-tunnels-and-remote-access.md) |
| [0018](0018-native-prometheus-and-fluent-bit.md) | Superseded by 0023; native Prometheus/Fluent Bit | [Observability](../guide/07-observability-and-alerting.md) |
| [0019](0019-open-webui-on-bigpc.md) | Open WebUI runs on bigpc beside llama.cpp | [Apps](../reference/apps.md) |
| [0020](0020-opencode-sandbox.md) | OpenCode sandbox microVM; read-only host config export; edge pairing without a relay | [Apps](../reference/apps.md) |
| [0021](0021-opencode-cluster-access-and-emulator.md) | OpenCode read-only cluster access and on-demand KVM emulator | [Apps](../reference/apps.md) |
| [0022](0022-vector-log-notifications.md) | Vector replaces Logtfy for per-event log notifications | [Observability](../guide/07-observability-and-alerting.md) |
| [0023](0023-operator-observability-stack.md) | Superseded by 0024; operator-based kube-prometheus-stack + Loki ruler alerting | [Observability](../guide/07-observability-and-alerting.md) |
| [0024](0024-grafana-native-observability-stack.md) | Grafana-native alerting with Alloy + standalone Prometheus; Vector kept for per-event ntfy | [Observability](../guide/07-observability-and-alerting.md) |
| [0025](0025-extend-microvm-boundary-authelia-cert-manager.md) | cert-manager and native Authelia move into Kata microVMs | [Platform and apps](../guide/02-platform-workloads-and-apps.md) |
| [0026](0026-filebrowser-prometheus-microvms.md) | Prometheus and FileBrowser move into Kata; FileBrowser uses a mapped Main NFS export | [Storage and backups](../guide/03-storage-and-backups.md) |

Accepted risks live separately in the [Security reference](../reference/security.md);
decision records link to them rather than duplicating the risk register.
