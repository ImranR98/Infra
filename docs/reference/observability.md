# Observability reference

Lookup details for metrics, logs, alerting, notifications, and detection. For
the walkthrough, read [Observability and alerting](../guide/07-observability-and-alerting.md).

## Collectors and stores

| Component | Location | Key contracts |
|---|---|---|
| `k8s-monitoring` HelmChart | `chart/templates/base/observability/k8s-monitoring.yaml` | Renders Alloy metrics/logs ConfigMaps plus kube-state-metrics and node-exporter in `platform` |
| `alloy-metrics` / `alloy-logs` | `srv0` chart dependencies + `chart/values.yaml` | Two static DaemonSets in `platform`; shared ServiceAccount `srv0-alloy`; discovery-only ClusterRole (no Secrets/RBAC writes); config-reloader sidecar; Alloy operator disabled |
| Prometheus | `chart/templates/base/observability/prometheus.yaml` | HelmChart in `base`; 180d retention; NFS PVC; remote-write receiver; Alertmanager disabled; no Kubernetes API credentials |
| Loki | `chart/templates/base/observability/loki.yaml` | HelmChart in `base`; SingleBinary filesystem storage on NFS; 180d retention; `max_query_length: 24h`; no ruler/dashboards |
| Grafana | `chart/templates/base/observability/grafana.yaml` | Native Deployment in `base`; OIDC-only UI via Authelia; local-apps PVC; provisioned datasources/rules/policies/contact points; alerting enabled |
| Falco | `chart/templates/base/security/falco.yaml` | HelmChart in `platform`; modern eBPF; CRI pod enrichment without cluster-wide Kubernetes RBAC; custom rules from `chart/files/falco-custom-rules.yaml`; metrics scraped by Alloy |
| `infra-health-exporter` | `chart/templates/base/observability/infra-health-exporter.yaml` | NFS/Jellyfin health metrics; PodMonitor scraped by Alloy |

Metrics/logs have no traces. Alloy tails pod logs from host `/var/log` into
Loki with labels (including `namespace`, `app`, `container`). Node-exporter runs
on the pod network and uses host mounts for filesystem metrics. Prometheus/Loki
Services are internal; use Grafana Explore or port-forward.

## Grafana alerting

Provisioning files mount at `/etc/grafana/provisioning/alerting/`:

- `rules.yaml` from `chart/files/alerting/grafana-rules.yaml` (rules);
- `policies.yaml` from `chart/files/alerting/grafana-policies.yaml` (policy tree);
- `contactpoints.yaml` from Secret `grafana-alerting-contactpoints`
  (webhook to `http://ntfy.base.svc.cluster.local:3000/srv0_services_grafana`
  with write-only Bearer token and Grafana ntfy template).

Alert groups and coverage (source is `grafana-rules.yaml`):

| Group | Rules cover |
|---|---|
| `node` | I/O pressure, low root filesystem, node readiness/pressure |
| `storage` | PVC Lost/Pending |
| `certs` | cert-manager ready false / expiration window |
| `jobs` | Renovate job freshness/failures; D4TA scheduled task failure/staleness |
| `security` | Falco critical events, Falco warning events, Falco detection degraded/scrape/drop |
| `workloads` | Deployment/StatefulSet/DaemonSet unavailable, container waiting/restarts/OOM, unschedulable pods, failed Jobs (excluding Renovate's job, covered by jobs group) |

Operational notes:

- Edit files, not the Grafana UI. Provisioned rules are overwritten on rollout.
- Removed/renamed rule UIDs are not pruned from an existing Grafana DB; delete
  obsolete rules once via UI/API or start with a fresh PVC.
- Datasource UIDs are pinned (`prometheus` and Loki's fixed UID); changing them
  breaks rule queries.
- Rules use the A query → B reduce → C threshold pattern with `noDataState: OK`
  unless `absent()` is used, and `execErrState: Error` (datasource errors produce
  `DatasourceError`).
- Falco Warning events fire `FalcoWarningEvent` (not `FalcoCriticalEvent`);
  Error and above fire the critical rule; Notice is log-only.

## ntfy and notifications

- ntfy runs in `base` with `local-apps` storage, a write-only account token for
  publishers, per-user read credentials, and topic access. Exposed at
  `ntfy.<SERVICES_DOMAIN>` via srv0 edge with CrowdSec/geoblock/rate limit.
- Ingress policy allows only Grafana, Logtfy, D4TA home, Renovate, CrowdSec
  LAPI, and the remote-access notifier.
- Public `ntfy.sh` topics are readable/writable by anyone who knows the topic;
  use the self-hosted service for private topics and the `ntfy.sh` fallback
  prefix only for preboot/edge-down/OpenCanary cases.
- Rotate the ntfy credentials/tokens through chart values/secret and redeploy;
  do not hard-code tokens in templates.

`logtfy` runs in `apps` on srv0 (reads pod logs via the Kubernetes API with
scoped RBAC plus host journal via a hostPath PVC) and in Compose on vps0
(Docker/journal logs). Configured modules cover SSH logins, Authelia logins,
Traefik access/geoblock events, preboot handshake, and similar signals. Module
parsing/`loggerArg` defaults live inside the upstream logtfy image and are not
vendored here; test new modules against a real log line and never print
tokens/auth headers.

## Other alert paths

- **Renovate:** six-hourly CronJob posts opened/updated PR summary to ntfy topic
  `srv0_services_renovate`; failure/freshness covered by Grafana job rules.
- **VPN `conn-notify`:** posts connection events to `srv0_services_vpn`; primes
  state on start and uses a per-peer cooldown.
- **CrowdSec:** posts bans/decisions to ntfy; Web UIs on both edges behind auth.
- **OpenCanary:** hostPort honeypot in `apps-privileged` with restricted egress;
  posts to an external ntfy.sh topic; outside Authelia/CrowdSec.
- **Uptime Kuma:** external watchdog on vps0 checking Grafana/ntfy health from
  outside srv0, notifying via ntfy.sh. Monitor definitions live in runtime state,
  not Git; exact checks/topics cannot be verified from source.

## Inspection and debugging

```bash
# kubectl unlocked in another terminal
kubectl -n base get deploy,pod,svc prometheus loki grafana ntfy
kubectl -n base logs deploy/grafana --since=5m | grep -iE 'provisioning|alerting|error'
kubectl -n base exec deploy/prometheus -c prometheus-server -- \
  promtool check config /etc/config/prometheus.yml
kubectl -n platform get pods -l app.kubernetes.io/name=alloy
kubectl -n platform logs -l app.kubernetes.io/name=falco --tail=100
```

Grafana API checks require a separate port-forward terminal and a password
variable; see [Inspect and troubleshoot](../how-to/inspect-and-troubleshoot.md).

## Known caveats

- Grafana is a critical single evaluator; the external Uptime Kuma watchdog
  covers Grafana/ntfy outages, and `DatasourceError` covers Prometheus outages.
  A stuck Grafana alert scheduler with a healthy `/api/health` endpoint remains
  an accepted gap.
- Alloy clustering needs memberlist TCP 12345 between Alloy pods; without it,
  duplicate samples can be rejected.
- Falco host eBPF does not see guest syscalls inside Kata microVMs. Triage
  exceptions with the `falco-exception-triage` skill and keep them scoped.
- Loki's custom-rules comment may mention older retention; configured retention
  is 180 days.
