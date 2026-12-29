# 0024 — Grafana-native observability stack with Alloy and Prometheus

**Status:** Accepted · **Recorded:** 2026-12-28

## Context

The Prometheus Operator stack (0023) supplied metrics, alerting and Grafana in
one chart but also brought Alertmanager, the Loki ruler, operator CRDs, a CRD
upgrade script, overlapping alert rules and custom inhibition. The goal is a
smaller stack where Grafana owns dashboards, Explore and all stateful alerting,
while keeping Prometheus as the metrics store and Vector for immediate per-event
notifications.

## Decision

- **Alloy is the single collector.** One official Alloy DaemonSet in `platform`
  gathers pod logs via the Kubernetes API and host `sshd` journal into Loki,
  host metrics via the embedded `unix` exporter, and scrapes kubelet/cAdvisor,
  kube-state-metrics, cert-manager, Falco, CoreDNS, D4TA FL0W, Prometheus and
  Loki. It remote-writes all metrics to Prometheus with `cluster` labels.
- **Prometheus is a standalone store.** The official `prometheus` chart runs
  single-instance in `base` with a 90-day `local-apps` PVC and the remote-write
  receiver enabled. Alertmanager, KSM/node-exporter/pushgateway subcharts and
  scraping are disabled; the chart's own config is replaced by
  `prometheus-config`.
- **kube-state-metrics is standalone** in `platform` with the Secrets collector
  excluded, scraped by Alloy.
- **Loki is storage only.** SingleBinary filesystem on `nfs-apps`, 180-day
  retention, no ruler and no Loki alert rules.
- **Grafana owns all stateful alerting.** The deprecated `grafana/grafana` chart
  is replaced by `grafana-community/grafana`. Alerts are file-provisioned in
  `chart/files/alerting/grafana-rules.yaml`; one webhook contact point sends to
  ntfy (`?template=grafana`); one policy tree groups by alert name and
  namespace. There is no Alertmanager, no inhibition, and no PrometheusRule or
  recording rule. The curated rules cover node health, storage, certificates,
  workloads, jobs, Falco degradation and Falco log events.
- **Dashboards are not vendored.** Pinned community dashboards are downloaded
  at Grafana pod start; only the custom `Kubernetes / Logs` dashboard is in Git.
- **Vector stays** on both hosts for immediate per-event notifications
  (Authelia logins, SSH logins, Traefik geoblock and vps0 preboot) per 0022.
  Stateful Grafana alerts do not provide one notification per event.

## Why / lesson

Removing the Operator and Alertmanager eliminates two CRD-dependent alerting
components and lets one collector feed all metrics and logs. Grafana is the only
place rules, notification policies and dashboards are evaluated or inspected.
The tradeoff is that Grafana becomes critical for all alerting, and file
provisioning does not prune deleted rules from Grafana's database. Keeping
Vector avoids turning immediate security notifications into grouped, delayed
alerts.

## Consequences

- Existing Prometheus history is not preserved; Prometheus uses a new PVC and
  Grafana uses a fresh `grafana-data` PVC rather than the old `grafana` claim.
  One-time cleanup removes leftover Prometheus Operator CRDs and old
  Prometheus/Alertmanager/Grafana PVCs after the old HelmCharts are removed.
- Alloy runs as root with `spc_t` and read-only host mounts for journal, node
  metrics and logs. It has read-only cluster RBAC for pods/nodes/namespaces and
  pod logs; KSM excludes Secrets.
- No Prometheus Operator, Alertmanager or Loki ruler remains; the CRD helper
  script is removed.
- Grafana is critical for both dashboards and alert evaluation. Uptime Kuma on
  vps0 remains the external watchdog, and preboot notification stays direct to
  public `ntfy.sh`.
- Retiring a Grafana rule requires deleting it explicitly; removing it from the
  file alone leaves the database entry.

## Revisit trigger

Grafana file provisioning becomes unmanageable, a second alert evaluator is
needed for availability, or a maintained stack covers metrics, logs, stateful
alerting and per-event notifications with less custom glue.

## References

[Observability guide](../guide/07-observability-and-alerting.md) ·
[Observability reference](../reference/observability.md) ·
[Decision 0022](0022-vector-log-notifications.md)
