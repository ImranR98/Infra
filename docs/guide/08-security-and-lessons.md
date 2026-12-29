# Security and lessons

**Goal of this chapter:** connect the security controls you have seen and
understand the design lessons that shaped the stack. **Time:** about 4 minutes.

## Trust boundaries

Think of security as layers, each with a clear boundary:

1. **Public edge (`vps0`):** public IP, TLS termination for vps0 apps, raw TLS
   passthrough for `home.*`, CrowdSec/geoblock/Authelia. An attacker reaching
   `home.*` still faces `srv0`'s own edge controls.
2. **Private origin (`srv0`):** not internet-reachable directly. Owns its
   certificate, `edge.routes` public/private placement, `private-access`
   (LAN/VPN only), and its own auth/IPS stack.
3. **Network:** default-deny ingress and egress per namespace; destination
   ingress allows are the app-to-app boundary; labelled apps use the explicit
   egress proxy. HostNetwork apps are the documented exceptions.
4. **Workload isolation:** non-root/read-only baseline where charts allow,
   dropped capabilities, disabled service-account tokens, PSA namespaces, and
   Kata microVMs for selected user-facing apps. HostPath/GPU/hostNetwork
   workloads stay on runc.
5. **Secrets and access:** real values live in gitignored `config/`; app
   secrets are mounted from Kubernetes Secrets; only narrow Roles can read
   specific Secrets. The `edge` namespace contains no app Secrets. Alloy is
   read-only for pods/nodes/namespaces/pod logs (no Secrets) with read-only
   host mounts, KSM excludes Secrets, Prometheus has no Kubernetes API RBAC,
   Vector is metadata-only, and CrowdSec certificate rotation uses a scoped Role.
6. **Supply chain and change:** images/charts are pinned (with documented
   exceptions), Renovate opens updates, Infra PRs require manual review and
   deploy, and validation checks security baselines.

The complete accepted-risk register (with why each risk is accepted and what
triggers a re-review), reviewed controls, and re-review commands are in the
[Security reference](../reference/security.md). Notable accepted risks include
Syncthing replicating the Infra tree (including config/backups) to trusted
devices, public apps that use their own auth and are not forward-authed, and
Falco not seeing inside Kata guests.

## Authentication in one place

- **Authelia** provides forward-auth for dashboards/internal UIs and OIDC for
  apps that support native OIDC.
- Structural access rules live in charts; personal users/groups live in
  `config/` (srv0) or rendered config (vps0). Do not add personal group names
  to charts.
- Some apps keep their own login (public apps listed in AR-14, plus some vps0
  apps); registration is disabled/gated where applicable.
- Do not combine forward-auth with an app that already uses HTTP Basic Auth on
  the same header.
- Nextcloud uses the declarative OIDC seed hook; `nextcloud.adminUser` must
  match an Authelia username. Immich and Open WebUI have similar declarative
  contracts in the [Apps reference](../reference/apps.md).

## Lessons that shaped the design

These are the decisions worth knowing even if you never read the full records:

- **Cluster-wide Secret readers were a bad default.** Traefik's Gateway
  provider forced a ClusterRole; moving Traefik and its routes into the `edge`
  namespace enabled namespaced RBAC and `edge`-only providers. The same lesson
  led to the least-privilege Secret access policy and a scoped CrowdSec cert-roll CronJob
  instead of broad Secret readers. See
  [decision 0006](../decisions/0006-edge-namespace-and-namespaced-traefik.md)
  and [decision 0015](../decisions/0015-least-privilege-secret-readers.md).
- **Gateway API did not fit the required middleware and RBAC model.** Traefik
  IngressRoute/Middleware with one `edge.routes` map and one exact-SAN
  certificate was the workable shape. See
  [decision 0007](../decisions/0007-edge-routes-tls-and-traefik-crds.md).
- **Helm does not upgrade CRDs.** The edge chart needs an explicit CRD helper
  on install/bumps. See decision 0007.
- **K3s HelmCharts are asynchronous.** A successful `helm upgrade` is not a
  rollout; verification across all workload namespaces is part of deployment.
  See [decision 0002](../decisions/0002-local-push-deployment.md).
- **Broad NFS permissions caused real failures, then too much trust.**
  `root_squash` is the default, dedicated exports exist only for root/fixed-UID
  microVM needs, and clients are narrowed to LAN + pod CIDR. See
  [decision 0011](../decisions/0011-storage-ownership-and-nfs-exceptions.md).
- **MicroVM isolation has tradeoffs.** It gives a VM boundary for selected
  apps, but Falco cannot see guest syscalls and virtiofsd opens files as host
  root, which is why microVM NFS needs mapped exports. Cert-manager and
  Authelia extend the boundary for control-plane value while Authelia's state
  moves to local-apps. See
  [decision 0012](../decisions/0012-kata-microvm-boundary.md) and
  [decision 0025](../decisions/0025-extend-microvm-boundary-authelia-cert-manager.md).
- **Simpler backup plumbing won.** Velero/RustFS and SSH pull backups were
  removed in favor of the existing label-driven D4TA State Backups task. See
  [decision 0013](../decisions/0013-d4ta-state-backups.md).
- **One alert evaluator.** Grafana evaluates and posts to ntfy; the
  Prometheus Operator and Alertmanager were retired, and an external watchdog
  covers srv0 outages. Vector remains only for immediate per-event
  notifications. See
  [decision 0024](../decisions/0024-grafana-native-observability-stack.md).
- **MTU and notifications are operational requirements.** Static 1280 MTU on
  the public tunnel and VPN connection notifications were learned from real
  path/flapping issues. See
  [decision 0017](../decisions/0017-public-exposure-mtu-and-notifications.md).
- **Documentation itself needs a source of truth.** Several docs drifted from
  scripts and chart values. The rule now: volatile facts (versions, lists,
  route orders, file paths) link to source or one canonical reference table;
  decisions record why and what was learned, with revisit triggers.

The full index, including decisions on config/secrets, upstream charts, two
edges, egress, Authelia, D4TA, backups, and Renovate, is in the
[decision index](../decisions/README.md).

## Where to go next

You have finished the guided tour. Use the [how-to index](../how-to/README.md)
when you need to do something, the reference pages when you need an exact
contract, and the decision records when you need history or rationale.

---

**Previous:** [Observability and alerting](07-observability-and-alerting.md) · **Back to docs index** [Documentation](../README.md)
