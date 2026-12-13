# Observability, alerting, and detection

The observability stack is intentionally kept even though it is not required to run
the apps. It uses in-cluster storage and a small set of dashboards.

## Metrics and logs

- **k8s-monitoring** (`platform`) renders the Alloy ConfigMaps plus
  kube-state-metrics and node-exporter. The Alloy operator is disabled; the base
  chart depends on the upstream `alloy` chart twice (`alloy-metrics` and
  `alloy-logs` aliases) with a shared `srv0-alloy` ServiceAccount and a
  discovery-only ClusterRole. It scrapes cluster/host metrics and tails pod logs
  from each node's `/var/log` (read-only host mount, `spc_t` for SELinux). The
  config-reloader sidecar watches the mounted ConfigMap and reloads Alloy after a
  `k8s-monitoring` config change; restart the DaemonSets only if a change does
  not reload.
- **Prometheus** is a single Deployment with a 200Gi `nfs-apps` PVC and 180-day
  retention; Alloy remote-writes to it.
- **Loki** runs in SingleBinary mode on `nfs-apps` with 180-day retention; Alloy ships
  pod logs to it.
- **Grafana** runs on a 5Gi `local-apps` PVC, uses Authelia OIDC, and provisions:
  - the six dotdc Kubernetes dashboards;
  - the upstream Loki Kubernetes logs dashboard (Grafana.com 15141);
  - the upstream Falco drill-down dashboard (Grafana.com 24355);
  - Grafana-managed alert rules, contact points, and the notification policy
    (see [Alerting](#alerting)). The older Grafana overview dashboard remains in
    the migrated Grafana database as an unmanaged legacy panel set. Both
    Grafana.com dashboards are pinned by `gnetId`/`revision`; Renovate updates
    the revision through a custom datasource.
- **infra-health-exporter** exports app health signals used by the dashboards/alerts.

Grafana is at `grafana.<SERVICES_DOMAIN>`. Prometheus and Loki are internal Services;
use Grafana Explore or `kubectl port-forward`.

## Alerting

- **Grafana unified alerting** is the evaluator. The rules live in
  `targets/srv0/k3s-base/files/alerting/grafana-rules.yaml` and are mounted from a
  ConfigMap into `/etc/grafana/provisioning/alerting/rules.yaml`.
- The contact point is a Grafana webhook to
  `http://ntfy.base.svc.cluster.local:3000/srv0_services_grafana?template=grafana`
  with the ntfy write-only token. ntfy's built-in `grafana` template turns the
  Grafana webhook payload into the notification title/message. The token is held
  in the `grafana-alerting-contactpoints` Secret, never in a ConfigMap.
- The notification policy in
  `targets/srv0/k3s-base/files/alerting/grafana-policies.yaml` groups by
  `alertname` + `namespace`, waits 30s, and repeats every 4h.
- Prometheus is the datasource only; it no longer evaluates alert rules and
  Alertmanager/`alertmanager-ntfy` are retired. When Prometheus is unreachable,
  the rules emit `DatasourceError` alerts and the notification policy forwards
  them. There is no separate datasource-down rule to maintain.
- The curated rule set is 16 rules in six groups:
  `node` (I/O pressure, disk free, node health), `storage` (PVC Lost/Pending),
  `certs` (not Ready or expiring), `jobs` (Renovate, backup job failed/stale),
  `security`
  (Falco critical events and detection health), and `workloads` (Deployment/
  StatefulSet/DaemonSet availability, container crash/restart/OOM problems,
  unschedulable pods, failed Jobs). Node rules are not pinned to the `srv0`
  hostname: they evaluate every node and the alert labels identify which one.
  Control-plane latency and stuck-rollout rules were intentionally dropped: node
  pressure and I/O alerts catch the root cause, and deploy-time
  `kubectl rollout status` catches stuck rollouts. The metrics remain available in
  Grafana for investigation.
- Every rule uses a Grafana Reduce + Threshold pipeline. The reduce step runs
  once per series, so each task/node/deployment/pod becomes its own alert
  instance with its labels preserved; the threshold fires when the reduced value
  is > 0. Expressions use PromQL `bool` to return 1/0, which matters when a real
  failure value is zero, such as 0% available replicas.
- Check the live path in the Grafana UI at **Alerting → Alert rules / Contact
  points**, or via the API:

  ```bash
  kubectl -n base port-forward svc/grafana 3000:80
  curl -s -u "admin:$GRAFANA_ADMIN_PASSWORD" \
    http://localhost:3000/api/prometheus/grafana/api/v1/rules | jq .
  ```

  Use the contact point's **Test** button in the UI to send a test notification.
- **Uptime Kuma on `vps0`** is the external watchdog. It monitors:
  - `Grafana srv0` → `https://grafana.<SERVICES_DOMAIN>/api/health`, 60s,
    `Ntfy.sh` notification.
  - `ntfy srv0` → `https://ntfy.<SERVICES_DOMAIN>/v1/health`, 60s, `Ntfy.sh`
    notification.

  Grafana's `/api/health` is an Authelia bypass; the rest of the Grafana route
  stays protected. Uptime Kuma's notifications use ntfy.sh, so they do not depend
  on Grafana or the in-cluster ntfy. These two monitors are the only manually
  configured checks; Uptime Kuma has no file provisioning. Everything on srv0 is
  provisioned from the repo.
- If Grafana or ntfy is down, Uptime Kuma is the out-of-band alert. If
  Prometheus is down, the `DatasourceError` alerts fire through Grafana. A stuck
  Grafana alert scheduler with a healthy HTTP endpoint is not detected.
- **Logtfy** runs on `srv0` and `vps0`, tails journal/container/Traefik logs, and
  posts selected events to ntfy (SSH logins, Authelia logins, geoblock decisions,
  public-exposure preboot handshakes).
- **public-exposure-watch** prints one line per preboot-client handshake so Logtfy can
  alert on a remote unlock.
- The Renovate CronJob posts a best-effort PR summary to ntfy after each run.

## Dashboards and operational UIs

| UI | Host | Notes |
|---|---|---|
| Grafana | `grafana.<SERVICES_DOMAIN>` | Authelia OIDC; dashboards and alerting |
| Headlamp | `k8s.<SERVICES_DOMAIN>` | Read-only Kubernetes UI via a scoped ClusterRole |
| Dozzle | `docker.<CLOUD_SERVICES_DOMAIN>` | vps0 container logs; read-only Docker socket proxy |
| Uptime Kuma | `uptime.<CLOUD_SERVICES_DOMAIN>` | Manual external checks for srv0 Grafana/ntfy and vps0 apps |
| CrowdSec Web UI | `crowdsec.<SERVICES_DOMAIN>` / `crowdsec.<CLOUD_SERVICES_DOMAIN>` | LAPI dashboards on both edges |
| ntfy | `ntfy.<SERVICES_DOMAIN>` | Notification service for apps and alerts |

## Falco and OpenCanary

- **Falco** is a modern-eBPF runtime sensor in `base`. It watches syscalls (CrowdSec
  covers HTTP/L7), writes JSON events, and exposes metrics to Alloy. Custom rules live
  in `targets/srv0/k3s-base/files/falco/custom-rules.yaml`; the
  `falco-exception-triage` skill documents the exception workflow. The app-scoped
  rules add warnings for interactive shells and unexpected service-account token
  reads; known API consumers are excepted. Base controllers keep their tokens but
  are outside the token-read rule to avoid alert noise.
- **OpenCanary** is a hostPort honeypot in `apps` (`21/3306/5000/8082/9418`). It has a
  restricted egress policy and posts alerts to an external `ntfy.sh` topic; it is not
  part of the Authelia/CrowdSec edge.

## Retention and failure behavior

Prometheus and Loki keep 180 days; Grafana/Loki/Prometheus are backed by the NFS and
local storage classes described in [Platform: storage](platform.md#storage). Losing
Grafana or ntfy stops notification delivery; Uptime Kuma on vps0 is the external
check for those two. Losing Prometheus stops alert evaluation; Grafana's
datasource-error rule reports it. Losing the rest of the observability stack does
not stop the apps.
