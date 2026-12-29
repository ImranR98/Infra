# Observability and alerting

**Goal of this chapter:** understand how metrics/logs are collected, how alerts
are evaluated and delivered, and how security events reach you. **Time:** about
7 minutes.

This stack has metrics and logs, no traces.

```text
srv0 platform: kube-state-metrics + node-exporter + Falco + Alloy logs + Vector
                      │ ServiceMonitors      │ pod logs via K8s API       │ narrow log events
                      ▼                      ▼                            ▼
srv0 base:   kube-prometheus-stack      Loki :3100 (180d)            Vector → ntfy
             Prometheus :9090 (90d)     local ruler ──┐
             Alertmanager :9093 ────────┐              │
                      │                 ▼              ▼
                      └──→ alerts → Alertmanager → ntfy base :3000
vps0: Vector / watchdogs / Uptime Kuma / CrowdSec ──→ ntfy (preboot → ntfy.sh direct)
```

## What runs where

| Host | Component | Role |
|---|---|---|
| srv0 `base` | `kube-prometheus-stack`, Loki, Grafana, Alertmanager, ntfy | Metrics/log stores, dashboard UI, alert routing, notifications |
| srv0 `platform` | KSM, node-exporter, Falco, Alloy logs, Vector | Exporters/log collector; Falco security events; Vector per-event ntfy notifications |
| srv0 `apps-privileged` | OpenCanary, D4TA FL0W | HostPort honeypot posting to public `ntfy.sh`; FL0W metrics via PodMonitor |
| vps0 | Vector, public-exposure watch, Uptime Kuma, CrowdSec | Edge/log notifications and external watchdog |

## Metrics and logs on srv0

`kube-prometheus-stack` is the single metrics chart in `base`. It installs the
Prometheus Operator, Prometheus, Alertmanager, Grafana, KSM and node-exporter
(KSM/node-exporter run in `platform` with their hardened settings) plus upstream
Kubernetes dashboards and alert rules. Prometheus scrapes API server,
kubelet/cAdvisor, CoreDNS and ServiceMonitor/PodMonitor targets (cert-manager,
Falco, infra-health-exporter, D4TA FL0W); K3s control-plane components not
exposed as standard services are disabled. A default scrape class adds
`cluster=k3s`/`k8s_cluster_name=k3s`.

KSM excludes the `secrets` collector so its ClusterRole cannot list Secrets.
Operator-managed resources have cluster RBAC; review rendered ClusterRoles on
upgrades. See [decision 0023](../decisions/0023-operator-observability-stack.md).

- **Prometheus** stores 90 days on a `local-apps` PVC (30s scrape interval).
- **Loki** runs SingleBinary with filesystem storage on `nfs-apps`, 180-day
  retention, bounded query limits, and a local ruler for Falco log alerts.
- **Grafana** is managed by the chart with an Authelia OIDC-only UI, persisted
  on `local-apps`, and provisioned Prometheus/Loki datasources. Upstream
  dashboards are disabled; the chart's generated init container downloads the
  pinned dotdc Kubernetes dashboards and the Falco Grafana.com dashboard on
  start (Renovate tracks their versions). The repo-owned `Kubernetes / Logs`
  dashboard is mounted inline and filters by namespace, app/workload (all
  replicas/containers of a deployment), and regex search. Loki chart dashboards
  are disabled. Break-glass local admin remains possible with `grafana-cli`.
- **Alloy logs** (official `alloy` chart) runs a single Deployment that collects
  pod logs through the Kubernetes API and writes them to Loki; its relabeling
  derives a `workload` label from the pod controller (Deployment/StatefulSet/
  DaemonSet/Job name) so dashboards can select an app across all its
  pods/containers. It has no host mounts and does not collect metrics or send
  notifications.
- **Falco** runs modern eBPF with CRI pod enrichment and no cluster-wide
  Kubernetes RBAC; custom rules live in `chart/files/falco-custom-rules.yaml`.
  Its metrics are scraped via its chart ServiceMonitor; it cannot see syscalls
  inside Kata guests.

## Alerting

Custom metric rules live in `targets/srv0/chart/files/alerting/prometheus-rules.yaml`
as a PrometheusRule; groups cover node, storage, certs, jobs, security, and
workloads. Alertmanager routes warnings/criticals to ntfy using the
`?template=alertmanager` webhook with the write-only token from a Secret;
Watchdog/InfoInhibitor go to a null receiver. Overlapping workload symptoms are
inhibited by root-cause alerts so one incident produces one notification.

Falco log events (`FalcoCriticalEvent`, `FalcoWarningEvent`) are evaluated by
Loki's local ruler from `targets/srv0/chart/files/alerting/loki-rules.yaml` and
sent to the same Alertmanager. Exact rule expressions are summarized in
[Observability reference](../reference/observability.md).

Key caveats:

- Edit files, not the UI; deploy `srv0` to apply PrometheusRule/ConfigMap changes.
- Test Alertmanager delivery by checking `/api/v2/alerts` and ntfy logs or by
  posting a synthetic alert to Alertmanager; do not use Grafana alert rules for
  per-event log notifications.
- `noDataState: OK`-style behavior is handled by writing alert expressions that
  return no series when healthy (avoid `bool` comparisons in Prometheus rules).
- Uptime Kuma on vps0 externally watches Grafana/ntfy health.

## ntfy and Vector

`ntfy` runs in `base` with environment-configured storage and tokens, exposed at
`ntfy.<SERVICES_DOMAIN>` behind CrowdSec/geoblock/rate limit. Ingress policy
allows only documented publishers (Alertmanager, Vector, D4TA home, Renovate,
VPN notifier, and Grafana if needed).

Self-hosted notifications are consolidated on `srv0_services_notifications`
(Alertmanager, Vector, Renovate, VPN, D4TA home relay) and
`vps0_services_notifications` (Vector); CrowdSec decisions do not post to ntfy.
Public `ntfy.sh` topics are shared by OpenCanary, vps0 preboot, and Uptime Kuma
(`<NTFY_SH_PUBLIC_SITE_TOPIC>`). Anyone who knows a public topic can read/write
it; self-hosted ntfy uses access control. Rotate tokens through chart
values/Secret and redeploy.

`Vector` ([decision 0022](../decisions/0022-vector-log-notifications.md))
publishes per-event log notifications only: on srv0 its DaemonSet reads
Authelia/Traefik pod logs (metadata-only RBAC, no Secrets) and host SSH journal,
then posts one HTTP request per matching event to ntfy
`srv0_services_notifications`. On vps0 it reads SSH journal and
`authelia`/`public-exposure-watch` Docker logs; preboot handshakes go directly
to public `ntfy.sh`. Geoblock keeps a 24-hour per-IP dedupe. Parsing is plain
VRL config in Git; verify new rules against real log lines.

## Other alert sources and detection

- **Renovate** runs in `base` and posts PR summaries via ntfy; failure/freshness
  is covered by Prometheus rules.
- **D4TA FL0W tasks** notify failures natively via the D4TA home relay to
  ntfy. Prometheus has no duplicate failed-task rule; `D4TATaskStale` only
  catches missed/late scheduled runs.
- **Remote-access `conn-notify`** posts VPN connection events to ntfy.
- **CrowdSec** enforces decisions; it does not send ntfy notifications.
- **OpenCanary** posts to the shared public `ntfy.sh` site topic.
- **Uptime Kuma** on vps0 checks Grafana/ntfy from outside srv0 and notifies
  via the shared public `ntfy.sh` site topic; monitors live in runtime state.
- **Falco** alerts flow through Loki ruler → Alertmanager. Use the
  `falco-exception-triage` skill/playbook for noisy events.

## "Why didn't I get an alert?"

1. Did the source emit the event/series? Check app logs or Prometheus/Loki
   Explore.
2. Did the collector see it? Check Alloy/Vector pods, Falco metrics, Prometheus
   scrape targets, service monitors, ingress/egress, and RBAC.
3. Did the rule fire? Check Prometheus `/api/v1/rules` and `/api/v1/alerts`, or
   Loki ruler logs; remember `for` periods and label selectors.
4. Did Alertmanager receive/route it? Check `/api/v2/alerts`, Alertmanager
   notification metrics/logs, the mounted ntfy token Secret, and NetworkPolicy.
5. If srv0/Grafana/ntfy is down, Uptime Kuma should alert through the external
   fallback.

Inspection commands and exact component references are in
[Observability reference](../reference/observability.md) and
[Inspect and troubleshoot](../how-to/inspect-and-troubleshoot.md).

### Why it is built this way

- **Operator-based upstream stack:** one chart supplies metrics, alerting,
  Grafana and dashboards; the official Alloy chart runs the logs-only pipeline
  directly without an Alloy Operator. See
  [decision 0023](../decisions/0023-operator-observability-stack.md).
- **Vector stays separate:** per-event log→ntfy notifications are not stateful
  alert rules. See [decision 0022](../decisions/0022-vector-log-notifications.md).

---

**Previous:** [Edge, TLS, and auth](06-edge-tls-and-auth.md) · **Next:** [Security and lessons](08-security-and-lessons.md)
