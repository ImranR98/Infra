# Observability reference

Lookup details for metrics, logs, alerting, notifications, and detection. For
the walkthrough, read [Observability and alerting](../guide/07-observability-and-alerting.md).

## Collectors and stores

| Component | Location | Key contracts |
|---|---|---|
| `kube-prometheus-stack` HelmChart | `chart/templates/base/observability/kube-prometheus-stack.yaml` | Official prometheus-community chart in `base`: Prometheus Operator, Prometheus (30s scrape, 90d retention on local-apps), Alertmanager, Grafana, default alert rules. Upstream dashboards are disabled; Grafana's generated init container downloads six pinned dotdc Kubernetes dashboards plus the Falco drilldown (24355) dashboard into Grafana's PVC, while the repo-owned `kubernetes-logs.json` dashboard is mounted inline from a ConfigMap. Renovate tracks the dotdc release and the Falco Grafana.com revision. KSM and node-exporter stay in `platform` with Secret collector excluded and pod-network/root/`spc_t`/`SYS_PTRACE` hardening. K3s control-plane scrapes/dashboards for etcd/controller-manager/scheduler/kube-proxy are disabled. |
| `loki` HelmChart | `chart/templates/base/observability/loki.yaml` | Official grafana-community chart in `base`; SingleBinary filesystem on `nfs-apps`; 180d retention; local ruler rules from ConfigMap `loki-rules`; ServiceMonitor/rules/alerts enabled; chart dashboards disabled. |
| `alloy-logs` HelmChart | `chart/templates/base/observability/alloy-logs.yaml` | Official `grafana/alloy` chart in `platform`; single Deployment gathering pod logs via the Kubernetes API (`loki.source.kubernetes`, no hostPath) and writing to `http://loki.base.svc.cluster.local:3100/loki/api/v1/push`; relabeling derives a `workload` label from the pod controller (Deployment/StatefulSet/DaemonSet/Job name) so dashboards filter per app/deployment; minimal read-only RBAC for pods/pods/log/namespaces; metrics/self-reporting/services disabled. |
| Vector | `chart/templates/base/observability/vector.yaml` | Native DaemonSet in `platform`; `kubernetes_logs` for Authelia/Traefik with metadata-only ClusterRole (pods/namespaces/nodes list/watch, no Secrets) plus host `journald` for SSH; HTTP sinks post one event per request to ntfy; `spc_t` and read-only `/var/log` + journal mounts. |
| `prometheus-node-exporter` / `kube-state-metrics` | deployed by `kube-prometheus-stack` into `platform` | Node host metrics and Kubernetes object metrics; Prometheus discovers both via ServiceMonitors. |
| Falco | `chart/templates/base/security/falco.yaml` | HelmChart in `platform`; modern eBPF; CRI pod enrichment without cluster-wide Kubernetes RBAC; custom rules from `chart/files/falco-custom-rules.yaml`; chart ServiceMonitor is scraped by Prometheus. |
| `infra-health-exporter` | `chart/templates/base/observability/infra-health-exporter.yaml` | NFS/Jellyfin health metrics; ServiceMonitor (with Prometheus text fallback in the default scrape class). No host mounts beyond hostPID for `/proc`. |

Prometheus discovers ServiceMonitors/PodMonitors/PrometheusRules from `base`,
`platform`, `apps-privileged`, and `apps`; a default scrape class adds
`cluster=k3s`/`k8s_cluster_name=k3s`. Operators are cluster-scoped components;
Prometheus/Loki Services are internal — use Grafana Explore or port-forward.
Application pods are scraped via annotations/ServiceMonitors where configured
(cert-manager, Falco, infra-health-exporter, D4TA FL0W PodMonitor).

## Grafana alerting

Alertmanager routes warnings/criticals to ntfy (`/srv0_services_notifications`,
webhook URL with `?template=alertmanager`, bearer token from mounted Secret
`alertmanager-ntfy`); `Watchdog`/`InfoInhibitor` route to `null`. Workload
alerts carry owner labels from a recording rule; root-cause pod alerts inhibit
generic pod-not-ready and workload-level duplicates, and `WorkloadUnavailable`
inhibits the matching upstream workload mismatch/rollout alerts. Alerts with a
`workload` label group by `namespace` and `workload`, so a down workload emits
one notification. Custom metric rules live in
`chart/files/alerting/prometheus-rules.yaml` and are applied as PrometheusRule
`infra-custom-alerts`; groups cover node/storage/certs/jobs/security/workloads
alerts. Update the file and deploy `srv0`; Prometheus reloads through the
operator config-reloader.

Falco log event alerts (`FalcoCriticalEvent`, `FalcoWarningEvent`) live in
`chart/files/alerting/loki-rules.yaml`, mounted into Loki's local ruler; the
ruler sends them to Alertmanager. Do not use Grafana-managed alert rules for
per-event log notifications.

Grafana is the dashboard/explore UI only. It is managed by
`kube-prometheus-stack` (Authelia OIDC-only using Secret `grafana-oidc-secret`,
admin Secret `grafana-admin-secret`, persistence on local-apps). Datasource UIDs
are `prometheus` and `loki`. `grafana.defaultDashboardsEnabled` is false and
the dashboard sidecar is disabled; instead `grafana.dashboardProviders` and
`grafana.dashboards` configure the chart-generated `download-dashboards` init
container. On Grafana pod start it fetches the pinned dotdc dashboards (root
folder) and the Falco Grafana.com dashboard into the `grafana` PVC
(`/var/lib/grafana/dashboards/{kubernetes,falco}`); datasource placeholders are
replaced with the `prometheus` datasource. The repo-owned logs dashboard
(`chart/files/dashboards/kubernetes-logs.json`, key `kubernetes-logs`, title
`Kubernetes / Logs`) is mounted inline over the same PVC path and filters by
namespace, `workload` (all pods/containers of a deployment/workload), and
regex search. Outbound HTTPS to GitHub/Grafana.com is required; a failed
download fails pod initialization (same model as the old native Grafana
downloader). Renovate tracks `dotdcDashboardsVersion` and the Falco Grafana.com
revision URL in `renovate.json`. Loki chart dashboards remain disabled.
Removing a dashboard entry does not delete its previously downloaded file from
the PVC; the inline logs dashboard shadows any old file at its path. Any logs
ingested before the `workload` label rollout lack that label, so selecting a
specific workload only shows logs collected afterward (`All` still matches).
The node-exporter ServiceMonitor sets `node`/`instance` from
the pod's node and rewrites `node_uname_info.nodename` from the `node` label so
the dotdc Nodes dashboard's `instance` variable works with the pod-network
exporter.

## ntfy and notifications

- ntfy runs in `base` with `local-apps` storage, a write-only account token for
  publishers, per-user read credentials, and topic access. Exposed at
  `ntfy.<SERVICES_DOMAIN>` via srv0 edge with CrowdSec/geoblock/rate limit.
- Ingress allows only Grafana (legacy contact point, if enabled), Alertmanager,
  Vector, D4TA home, Renovate, and the remote-access notifier.
- Public `ntfy.sh` topics: use the shared public site topic
  (`<NTFY_SH_PUBLIC_SITE_TOPIC>`) only for preboot/edge-down, OpenCanary, and
  Uptime Kuma.
- Rotate ntfy credentials/tokens through chart values/Secret and redeploy; do
  not hard-code tokens in templates.

`Vector` ([decision 0022](../decisions/0022-vector-log-notifications.md)) is
kept as the per-event log notification path: on srv0 its DaemonSet watches
Authelia/Traefik pod logs and host SSH journal and sends one ntfy request per
match to `srv0_services_notifications`; on vps0 Compose it watches SSH,
Authelia, and preboot-watch logs (`vps0_services_notifications`, with the
preboot handshake sent directly to public `ntfy.sh`). Alloy never sends ntfy;
Alertmanager never handles per-event login notifications.

## Other alert paths

- **Renovate:** six-hourly CronJob posts opened/updated PR summary to
  `srv0_services_notifications`; failure/freshness covered by Prometheus rules.
- **D4TA FL0W tasks:** failures notify natively through the D4TA home relay to
  `srv0_services_notifications`. Do not add a Prometheus failed-task rule for
  tasks with FL0W notifications enabled; Prometheus only keeps
  `D4TATaskStale` for missed/late scheduled runs.
- **VPN `conn-notify`:** posts connection events to
  `srv0_services_notifications`; primes state on start and uses a per-peer
  cooldown.
- **CrowdSec:** ban/decision notifications are disabled.
- **OpenCanary:** hostPort honeypot in `apps-privileged` with restricted egress;
  posts to the shared public `ntfy.sh` site topic.
- **Uptime Kuma:** external watchdog on vps0 checking Grafana/ntfy health from
  outside srv0, notifying via the shared public `ntfy.sh` site topic.

## Inspection and debugging

```bash
# kubectl unlocked in another terminal
kubectl -n base get deploy,sts,pod,svc prometheus-kube-prometheus-stack-prometheus loki grafana prometheus-kube-prometheus-stack-operator
kubectl -n base port-forward svc/kube-prometheus-stack-prometheus 9090:9090
kubectl -n base port-forward svc/kube-prometheus-stack-alertmanager 9093:9093
kubectl -n base port-forward svc/grafana 3000:80
kubectl -n base logs deploy/grafana --since=5m | grep -iE 'provisioning|error'
kubectl -n platform get pods -l app.kubernetes.io/instance=alloy-logs
kubectl -n platform logs -l app.kubernetes.io/instance=alloy-logs --tail=50
kubectl -n platform get pods -l app.kubernetes.io/name=vector
kubectl -n platform logs -l app.kubernetes.io/name=vector --tail=100
kubectl -n platform logs -l app.kubernetes.io/name=falco --tail=100
```

Prometheus targets: `curl -s http://127.0.0.1:9090/api/v1/targets`. Rules:
`curl -s http://127.0.0.1:9090/api/v1/rules`. Alertmanager alerts:
`curl -s http://127.0.0.1:9093/api/v2/alerts`. Grafana API checks need a separate
port-forward terminal and a password variable; see
[Inspect and troubleshoot](../how-to/inspect-and-troubleshoot.md).
`scripts/opencode-grafana-token.sh` creates the OpenCode Viewer token Secret.

## Known caveats

- Alertmanager is the stateful alert notification path; the external Uptime
  Kuma watchdog covers Grafana/ntfy outages, and `DatasourceError` covers
  Prometheus outages.
- Prometheus scrapes kubelet/cAdvisor directly over the node LAN address
  (:10250) and needs the narrow `egress-prometheus.yaml` allow. The Prometheus
  Operator has cluster-scoped RBAC; Alloy logs has only read-only cluster RBAC
  for pods/pods/log/namespaces; KSM excludes Secrets.
- `scripts/apply-observability-crds.sh` must run before first install or a
  chart bump that changes Prometheus Operator CRDs.
- Alloy gathers pod logs via the Kubernetes API (RBAC pods/logs); Vector still
  reads host `/var/log` and journal for notification rules. Vector geoblock
  dedupe state is in memory and resets on restart.
- Falco host eBPF does not see syscalls inside Kata microVMs. Triage exceptions
  with the `falco-exception-triage` skill and keep them scoped.
