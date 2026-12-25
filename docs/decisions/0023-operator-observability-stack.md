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
  ServiceMonitor/recording rules/alerts/dashboards and local ruler, and prune
  dashboards for distributed/object-store or Promtail-only layouts. Grafana has
  Datasources Prometheus and Loki (Authelia OIDC-only, chart-managed dashboard
  sidecars) and keeps the `grafana` Service on port 80 for the edge route.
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
- Grafana dashboards: upstream panels that depend on zero-anomaly filters,
  30d history, or metrics absent from K3s/Grafana 13 may show no data by
  design; Loki Logs/Operational/Recording Rules dashboards are disabled.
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
