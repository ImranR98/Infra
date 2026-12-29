# 0023 — Prometheus Operator observability stack with direct Alloy logs and Vector notifications

**Status:** Superseded by [0024](0024-grafana-native-observability-stack.md) · **Recorded:** 2026-12-25

## Context

The native Prometheus/Fluent Bit stack required hand-written scrape configs,
Grafana provisioning and dashboard download plumbing. A greenfield,
low-maintenance setup should rely on upstream charts and their defaults while
keeping per-event log→ntfy notifications (Authelia logins, SSH logins, Traefik
geoblock and the vps0 preboot handshake), which stateful Grafana alerting does
not provide reliably.

## Decision

- Deploy `kube-prometheus-stack` in `base` for the Prometheus Operator,
  Prometheus (30s scrape, 90d retention on local-apps), Alertmanager, Grafana,
  kube-state-metrics (in `platform`, Secret collector excluded), node-exporter
  (in `platform`, pod-network hardening) and the upstream alert rules. Disable
  K3s-nonexistent etcd/controller-manager/scheduler/kube-proxy scrapes and
  dashboards. Discovery uses a default scrape class adding
  `cluster=k3s`/`k8s_cluster_name=k3s` and the text fallback needed by
  `infra-health-exporter`; ServiceMonitors/PodMonitors/PrometheusRules are
  selected from `base`, `platform`, `apps-privileged`, and `apps`.
- Alertmanager routes warnings/criticals to ntfy via
  `?template=alertmanager` with the write-only token from a mounted Secret;
  Watchdog/InfoInhibitor go to a null receiver. Custom rules live in
  `chart/files/alerting/prometheus-rules.yaml` as a PrometheusRule; Loki ruler
  evaluates Falco log rules from `chart/files/alerting/loki-rules.yaml` and
  notifies the same Alertmanager.
- Deploy the `loki` chart as SingleBinary on `nfs-apps`, enable its
  ServiceMonitor/recording rules/alerts and local ruler, and disable the chart's
  Loki metric dashboards. Grafana has Datasources Prometheus and Loki (Authelia
  OIDC-only) and keeps the `grafana` Service on port 80 for the edge route.
  Upstream Grafana dashboards and the dashboard sidecar are disabled. Instead
  the Grafana chart's generated `download-dashboards` init container pulls the
  old six dotdc Kubernetes dashboards plus the Falco (24355) Grafana.com
  dashboard into Grafana's PVC using pinned URLs; Renovate tracks the dotdc
  version and Grafana.com revision. The Loki logs dashboard is repo-owned
  (`chart/files/dashboards/kubernetes-logs.json`, key `kubernetes-logs`) and
  filters namespace + `workload` + search, where Alloy relabeling derives
  `workload` from the pod controller (Deployment, StatefulSet, DaemonSet or Job
  name) so all replicas/containers of an app are shown together. This replaces
  Grafana.com 15141/22874/18007, which expected unavailable `stream`/`pod`
  labels or filtered per container/job.
- Ship pod logs with the official `alloy` chart (logs-only, Kubernetes API
  gathering, no hostPath, single Deployment; no Alloy Operator or Alloy CRDs)
  to Loki. Keep the narrow Vector DaemonSet on srv0 and Vector in vps0 Compose
  for per-event ntfy notifications only; Alloy never sends ntfy.
- Prometheus Operator CRDs were upgraded with a server-side apply helper
  (since removed with the operator stack in 0024).

## Why / lesson

One upstream monitoring chart supplies the metrics stack, Alertmanager routing,
Grafana and default dashboards/rules; the official Alloy chart runs a small
repo-owned logs-only pipeline directly, avoiding the Alloy Operator, its CRDs
and broader generated RBAC. Vector remains the deliberate exception for
stateless per-event notifications. The tradeoff is a small all-config pipeline
in Git and Prometheus Operator CRD upgrade glue, accepted for maintainability
and documented in Security AR-7.

## Consequences

- Prometheus, Grafana, Loki, KSM, node-exporter, Alloy and Vector run from
  upstream charts/operator-managed resources; Fluent Bit, the native Grafana
  Deployment/downloader and Grafana-managed alert rules are removed.
- Prometheus uses a local-apps PVC; old Prometheus/Loki historical data is not
  preserved. Alertmanager and Loki ruler are the single notification path for
  alerts; Vector still owns per-event log notifications.
- Grafana dashboards: the old dotdc/Falco set loads from pinned external URLs
  into Grafana's PVC while the repo-owned Kubernetes / Logs dashboard is
  mounted inline; upstream and Loki chart dashboards are disabled. Grafana pod
  startup depends on GitHub/Grafana.com HTTPS, and removing a downloaded
  dashboard entry may leave its old file in the PVC. Renovate tracks the dotdc
  release and the Falco Grafana.com dashboard revision. Logs collected before
  the `workload` label was added lack it, so specific-workload queries only
  match newer logs until old data ages out under Loki's 180-day retention.
- The Prometheus Operator has cluster-scoped RBAC; Alloy logs has minimal
  read-only cluster RBAC for pods/pods/log/namespaces (no Secrets); KSM still
  excludes Secrets. Review ClusterRoles on upgrades.

## Revisit trigger

A simpler managed/self-hosted stack covers metrics, logs, default dashboards,
alerting and per-event notifications with less custom glue, or the operator/CRD
upgrade burden outweighs the configuration savings.

## References

[Observability reference](../reference/observability.md) ·
[Guide: Observability and alerting](../guide/07-observability-and-alerting.md) ·
[Decision 0022](0022-vector-log-notifications.md)
