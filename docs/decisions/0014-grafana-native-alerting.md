# 0014 — Grafana-native alerting

**Status:** Superseded by [0024](0024-grafana-native-observability-stack.md) · **Recorded:** 2026-12-21

## Context

Metrics and logs live in Prometheus and Loki. Prometheus Alertmanager plus a
separate ntfy bridge added another moving part, while Grafana already had the
datasources and UI for threshold rules.

## Decision

- Grafana unified alerting evaluates file-provisioned rules and posts directly
  to the in-cluster ntfy Service using its `grafana` webhook template and a
  write-only token in a Secret. Alertmanager is disabled.
- Rules live in `chart/files/alerting/grafana-rules.yaml` and policies in
  `grafana-policies.yaml`; edit files, not the UI. Provisioning does not prune
  removed rules from an existing DB, and datasource UIDs are pinned.
- Falco warning/error+ events route through Loki to Grafana (`FalcoWarningEvent`,
  `FalcoCriticalEvent`); detection degradation/scrapes have their own rule.
- External Uptime Kuma on `vps0` checks Grafana/ntfy health from outside srv0
  and notifies via ntfy.sh. Datasource errors produce `DatasourceError`; a stuck
  Grafana alert scheduler with healthy `/api/health` remains an accepted gap.

## Why / lesson

One evaluator and one notification path replaced a bridge and duplicate rule
systems. The lesson from removing the bridge is that provisioning state can
persist in Grafana's DB: removed rules need an explicit one-time deletion, and
an external watchdog is needed because the evaluator is now critical.

## Consequences

Grafana owns alert state and must be healthy; notification delivery depends on
ntfy or the external fallback. Alert rule changes require a deploy and a
provisioning/rule-health check.

## Revisit trigger

Grafana alerting cannot meet requirements, or high availability requires
splitting evaluation from presentation.

## References

[Guide: Observability and alerting](../guide/07-observability-and-alerting.md) ·
[Observability reference](../reference/observability.md#grafana-alerting)
