# 0018 — Native Prometheus scraping and Fluent Bit log shipping

**Status:** Superseded by [0023](0023-operator-observability-stack.md) · **Recorded:** 2026-12-21

## Context

The srv0 observability stack used Grafana's `k8s-monitoring` chart to generate
Alloy configurations and run two Alloy DaemonSets (`alloy-metrics` ~734 MiB and
`alloy-logs` ~113 MiB) plus KSM/node-exporter. Memory pressure on the
single-node host made those collectors the second-largest removable consumer
after moving Open WebUI, while Grafana-managed alerting and dashboards had to
stay intact.

## Decision

- Remove the `k8s-monitoring` chart, both Alloy subcharts, their RBAC and
  config-reloaders from the `srv0` chart.
- Keep the official `prometheus-community/prometheus` chart as the TSDB and
  native scraper: enable its built-in Kubernetes SD jobs for API server,
  kubelet and cAdvisor, and add static jobs for KSM, node-exporter, CoreDNS,
  cert-manager, Falco, D4TA FL0W, `infra-health-exporter`, and Prometheus
  itself. Prometheus gets a discovery-only ClusterRole with no Secret access.
- Deploy `kube-state-metrics` and `prometheus-node-exporter` from their
  official prometheus-community charts; exclude the KSM `secrets` collector so
  its ClusterRole cannot list Secrets.
- Replace Alloy logs with the official Fluent Bit chart in `platform`. It tails
  `/var/log/containers/*.log` read-only under `spc_t`, adds Kubernetes labels
  via the Kubernetes filter, pushes to the existing Loki, and preserves the
  raw log line for existing `| json` Loki queries (including Falco alerts).
- Keep Grafana as the single alert evaluator/notifier, keep its provisioned
  rules and dashboards, and move CR-based scrape targets (ServiceMonitor /
  PodMonitor) to scrape annotations/static jobs rather than adding a
  Prometheus Operator or Alertmanager.

## Why / lesson

Metrics/logs do not require a full operator or a config-generating chart on a
single-node cluster. Prometheus can discover Kubernetes targets directly with a
read-only role, and Fluent Bit covers the log tailing path with a much smaller
footprint. Keeping metric names, job labels (`falco-metrics` in particular),
Loki labels (`namespace`, `pod`, `container`, `app`), and the pinned Grafana
datasource UIDs avoids rewriting the alert rules and dashboards. Vendor dashboards
and rule bundles that depend on Alertmanager were rejected because alerts must
stay Grafana-managed and least-privilege RBAC matters more than bundling.

## Consequences

- The repo has no Alloy, `k8s-monitoring`, Prometheus Operator, or Alertmanager
  components; Prometheus now has Kubernetes API discovery access and needs a
  narrow base-namespace egress policy for kubelet/exporters.
- KSM excludes Secret metrics; dashboards/alerts must not rely on
  `kube_secret_*` series.
- Fluent Bit's `app` label maps from pod `app.kubernetes.io/name`; Loki queries
  relying on the old Alloy fallback labels for pods without that label may need
  adjustment.
- Reconciliation and alert paths are verified after rollout via Grafana rule
  health and ntfy delivery.

## Revisit trigger

Metrics cardinality or scrape load outgrows single-process Prometheus, a
multi-node cluster needs clustered collection, or a vendor-managed
alerting/dashboard stack is adopted (for example Grafana Cloud).

## References

[Observability reference](../reference/observability.md) ·
[Guide: Observability and alerting](../guide/07-observability-and-alerting.md) ·
[Security AR-7](../reference/security.md#accepted-risks)
