# Observability reference

Lookup details for metrics, logs, alerting, notifications, and detection. For
the walkthrough, read [Observability and alerting](../guide/07-observability-and-alerting.md).

## Collectors and stores

| Component | Location | Key contracts |
|---|---|---|
| `kube-state-metrics` HelmChart | `chart/templates/base/observability/exporters.yaml` | Official prometheus-community chart in `platform`; Secret collector excluded; Prometheus scrapes `kube-state-metrics:8080` via a static job |
| `node-exporter` HelmChart | `chart/templates/base/observability/exporters.yaml` | Official prometheus-community chart in `platform` on the pod network; root + `spc_t` + `SYS_PTRACE` for host filesystem metrics; Prometheus discovers the pod via Kubernetes SD |
| `fluent-bit` HelmChart | `chart/templates/base/observability/exporters.yaml` | Official Fluent Bit chart in `platform`; DaemonSet tails host `/var/log/containers/*.log` read-only under `spc_t`; Kubernetes filter adds labels; Loki output at `loki.base.svc.cluster.local:3100`; RBAC pods/namespaces get/list/watch only |
| Vector | `chart/templates/base/observability/vector.yaml` | Native DaemonSet in `platform`; `kubernetes_logs` for Authelia/Traefik with metadata-only ClusterRole (pods/namespaces/nodes list/watch, no Secrets), host `journald` for SSH; HTTP sinks post one event per request to ntfy; `spc_t` and read-only `/var/log` + journal host mounts |
| Prometheus | `chart/templates/base/observability/prometheus.yaml` + `prometheus-rbac.yaml` | HelmChart in `base`; 180d retention; NFS PVC; native Kubernetes SD scraping (API server, kubelet/cadvisor) plus static jobs for KSM, node-exporter, CoreDNS, cert-manager, Falco, D4TA FL0W, `infra-health-exporter`, and itself; Alertmanager disabled; discovery-only ClusterRole (no Secrets/RBAC writes) |
| Loki | `chart/templates/base/observability/loki.yaml` | HelmChart in `base`; SingleBinary filesystem storage on NFS; 180d retention; `max_query_length: 24h`; no ruler/dashboards |
| Grafana | `chart/templates/base/observability/grafana.yaml` | Native Deployment in `base`; OIDC-only UI via Authelia; local-apps PVC; provisioned datasources/rules/policies/contact points; alerting enabled |
| Falco | `chart/templates/base/security/falco.yaml` | HelmChart in `platform`; modern eBPF; CRI pod enrichment without cluster-wide Kubernetes RBAC; custom rules from `chart/files/falco-custom-rules.yaml`; `falco-metrics` Service scraped by Prometheus; no ServiceMonitor |
| `infra-health-exporter` | `chart/templates/base/observability/infra-health-exporter.yaml` | NFS/Jellyfin health metrics; Service scraped by Prometheus; no PodMonitor |

Metrics/logs have no traces and no Prometheus Operator/Alloy/remote-write
components. Prometheus keeps the historical k8s-monitoring job names
(`integrations/kubernetes/...`, `integrations/node_exporter`) and adds the
`cluster="k3s"`/`k8s_cluster_name="k3s"` labels so the existing dotdc
dashboards and historical series continue to match; node-exporter rewrites
`node_uname_info.nodename` to the node label. Fluent Bit tails pod logs from
host `/var/log` into Loki with
`namespace`, `pod`, `container`, and `app` labels (`app` from the pod's
`app.kubernetes.io/name` label) and preserves the raw log line for Loki queries
such as Falco's `| json` pipeline. Node-exporter runs on the pod network and
uses host mounts for filesystem metrics. Prometheus/Loki Services are internal;
use Grafana Explore or port-forward.

## Grafana alerting

Provisioning files mount at `/etc/grafana/provisioning/alerting/`:

- `rules.yaml` from `chart/files/alerting/grafana-rules.yaml` (rules);
- `policies.yaml` from `chart/files/alerting/grafana-policies.yaml` (policy tree);
- `contactpoints.yaml` from Secret `grafana-alerting-contactpoints`
  (webhook to `http://ntfy.base.svc.cluster.local:3000/srv0_services_notifications`
  with write-only Bearer token and Grafana ntfy template).

Alert rules and group coverage are defined in
`chart/files/alerting/grafana-rules.yaml`; groups are `node`, `storage`,
`certs`, `jobs`, `security`, and `workloads`.

Operational notes:

- Edit files, not the Grafana UI. Provisioned rules are overwritten on rollout.
- Removed/renamed rule UIDs are not pruned from an existing Grafana DB; delete
  obsolete rules once via UI/API or start with a fresh PVC.
- Datasource UIDs are pinned (`prometheus` and Loki's fixed UID); changing them
  breaks rule queries.
- Rules use the A query → B reduce → C threshold pattern with
  `noDataState: OK` unless `absent()` is used, and `execErrState: Error`
  (datasource errors produce `DatasourceError`).
- Falco Warning events fire `FalcoWarningEvent` (not `FalcoCriticalEvent`);
  Error and above fire the critical rule; Notice is log-only.
- The Falco degraded alert requires `up{job="falco-metrics"}`; the static
  Prometheus job keeps that job label.

## ntfy and notifications

- ntfy runs in `base` with `local-apps` storage, a write-only account token for
  publishers, per-user read credentials, and topic access. Exposed at
  `ntfy.<SERVICES_DOMAIN>` via srv0 edge with CrowdSec/geoblock/rate limit.
- Ingress policy allows only Grafana, Vector, D4TA home, Renovate, and the
  remote-access notifier.
- Public `ntfy.sh` topics are readable/writable by anyone who knows the topic;
  use the self-hosted service for private topics and the single shared public
  `ntfy.sh` site topic (`<NTFY_SH_PUBLIC_SITE_TOPIC>`) only for preboot/edge-down
  and OpenCanary/Uptime Kuma cases.
- Rotate the ntfy credentials/tokens through chart values/secret and redeploy;
  do not hard-code tokens in templates.

`Vector` runs as a DaemonSet in `platform` on srv0 (pod logs via
`kubernetes_logs` with metadata-only RBAC plus host journal via `journald`) and
as a Compose service on vps0 (Docker/journal logs). Configured rules cover SSH
logins, Authelia logins, Traefik geoblock events, and the vps0 preboot
handshake. Config/VRL lives in the srv0 chart and vps0 compose configs; srv0
events go to `srv0_services_notifications` (shared with Grafana, Renovate, VPN,
and the D4TA home relay), and vps0 events go to `vps0_services_notifications`.
The vps0 preboot event goes directly to the shared public `ntfy.sh` site topic,
while other vps0 events use self-hosted ntfy with retry buffering. See
[decision 0022](../decisions/0022-vector-log-notifications.md); test new rules
against real log lines and never print tokens/auth headers.

## Other alert paths

- **Renovate:** six-hourly CronJob posts opened/updated PR summary to ntfy topic
  `srv0_services_notifications`; failure/freshness covered by Grafana job rules.
- **VPN `conn-notify`:** posts connection events to `srv0_services_notifications`;
  primes state on start and uses a per-peer cooldown.
- **CrowdSec:** Web UIs on both edges run behind auth; ban/decision notifications
  are disabled and do not post to ntfy.
- **OpenCanary:** hostPort honeypot in `apps-privileged` with restricted egress;
  posts to the shared public `ntfy.sh` site topic; outside Authelia/CrowdSec.
- **Uptime Kuma:** external watchdog on vps0 checking Grafana/ntfy health from
  outside srv0, notifying via the shared public `ntfy.sh` site topic. Monitor
  definitions live in runtime state, not in Git.

## Inspection and debugging

```bash
# kubectl unlocked in another terminal
kubectl -n base get deploy,pod,svc prometheus loki grafana ntfy
kubectl -n base logs deploy/grafana --since=5m | grep -iE 'provisioning|alerting|error'
kubectl -n base exec deploy/prometheus -c prometheus-server -- \
  promtool check config /etc/config/prometheus.yml
kubectl -n platform get pods -l app.kubernetes.io/name=fluent-bit
kubectl -n platform logs -l app.kubernetes.io/name=fluent-bit --tail=100
kubectl -n platform logs -l app.kubernetes.io/name=vector --tail=100
kubectl -n platform logs -l app.kubernetes.io/name=falco --tail=100
```

Grafana API checks require a separate port-forward terminal and a password
variable; see [Inspect and troubleshoot](../how-to/inspect-and-troubleshoot.md).
The OpenCode sandbox has narrow in-cluster read access to Prometheus/Loki and
a Grafana Viewer token Secret created/updated by
`scripts/opencode-grafana-token.sh` (never the admin password); see
[decision 0021](../decisions/0021-opencode-cluster-access-and-emulator.md).

## Known caveats

- Grafana is a critical single evaluator; the external Uptime Kuma watchdog
  covers Grafana/ntfy outages, and `DatasourceError` covers Prometheus outages.
  A stuck Grafana alert scheduler with a healthy `/api/health` endpoint remains
  an accepted gap.
- Prometheus now scrapes kubelet/cadvisor directly over the node LAN address
  (:10250) and needs its narrow `egress-prometheus.yaml` allow; Kubernetes API
  discovery uses a read-only ClusterRole with no Secrets access.
- kube-state-metrics excludes the `secrets` collector, so its ClusterRole does
  not list Secrets.
- Fluent Bit preserves the raw container log line; Loki queries must parse JSON
  log lines in-query as before. The `app` label comes from
  `app.kubernetes.io/name`.
- Vector's geoblock dedupe state is in memory (resets on Vector restart, like
  the previous /tmp state). vps0 login events do not automatically fail over to
  public `ntfy.sh`; only the preboot handshake is routed there directly (the
  same shared site topic also carries OpenCanary and Uptime Kuma notifications).
- Falco host eBPF does not see syscalls inside Kata microVMs. Triage
  exceptions with the `falco-exception-triage` skill and keep them scoped.
