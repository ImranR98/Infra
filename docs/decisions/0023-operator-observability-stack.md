# 0023 — Operator-based observability stack with Vector notifications

**Status:** Accepted · **Recorded:** 2026-12-25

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
  (in `platform`, pod-network hardening) and the upstream Kubernetes dashboards
  and alert rules. Disable K3s-nonexistent etcd/controller-manager/scheduler/
  kube-proxy scrapes and their dashboards. Discovery uses a default scrape class
  adding `cluster=k3s`/`k8s_cluster_name=k3s` and the text fallback needed by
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
  OIDC-only) and keeps the `grafana` Service on port 80 for the edge route. Its
  dashboard sidecar searches only `base` and its allowlist loads only the three
  upstream node/pod resource dashboards (`kube-prometheus-stack-nodes`,
  `kube-prometheus-stack-k8s-resources-node`,
  `kube-prometheus-stack-k8s-resources-pod`) plus the repo-owned
  `kubernetes-logs` dashboard (`chart/files/dashboards/kubernetes-logs.json`).
- Ship pod logs with `k8s-monitoring` (Alloy logs-only, Kubernetes API gathering,
  no hostPath) to Loki. Keep the narrow Vector DaemonSet on srv0 and Vector in
  vps0 Compose for per-event ntfy notifications only; Alloy never sends ntfy.
- Operators/CRDs are upgraded with `scripts/apply-observability-crds.sh`
  (server-side apply from the pinned chart versions) before chart bumps.

## Why / lesson

One upstream monitoring chart supplies the metrics stack, Alertmanager routing,
Grafana and default dashboards/rules; the log-collection chart generates the
Alloy pipeline, so the repo has no hand-written scrape or Alloy component
config. Vector remains the deliberate exception for stateless per-event
notifications. The tradeoff is operator/CRD complexity and broader generated
RBAC, accepted for maintainability and documented in Security AR-7.

## Consequences

- Prometheus, Grafana, Loki, KSM, node-exporter, Alloy and Vector run from
  upstream charts/operator-managed resources; Fluent Bit, the native Grafana
  Deployment/downloader and Grafana-managed alert rules are removed.
- Prometheus uses a local-apps PVC; old Prometheus/Loki historical data is not
  preserved. Alertmanager and Loki ruler are the single notification path for
  alerts; Vector still owns per-event log notifications.
- Grafana dashboards: only three upstream node/pod resource dashboards and the
  repo-owned logs dashboard load; the rest of the upstream and Loki chart
  dashboards are ignored/disabled. The `Node (Pods)` memory-compaction panel is
  empty because this kernel/node-exporter lacks `node_vmstat_compact_stall`.
  Chart upgrades that rename the allowlisted dashboard ConfigMaps require an
  allowlist update.
- Operators have cluster-scoped RBAC (including RBAC escalation for Alloy
  Operator); KSM still excludes Secrets. Review ClusterRoles on upgrades.

## Revisit trigger

A simpler managed/self-hosted stack covers metrics, logs, default dashboards,
alerting and per-event notifications with less custom glue, or the operator/CRD
upgrade burden outweighs the configuration savings.

## References

[Observability reference](../reference/observability.md) ·
[Guide: Observability and alerting](../guide/07-observability-and-alerting.md) ·
[Decision 0022](0022-vector-log-notifications.md)
