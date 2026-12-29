# Observability and alerting

**Goal of this chapter:** understand how metrics and logs are collected, how
alerts are evaluated and delivered, and how security events reach you. **Time:**
about 6 minutes.

This stack has metrics and logs, no traces. Grafana owns dashboards, Explore,
and stateful alerting; Vector remains for immediate per-event notifications.

```text
srv0 platform: Alloy DaemonSet ──metrics──► Prometheus (base, 90d)
                       │  host metrics, kubelet/cAdvisor, KSM,
                       │  cert-manager, Falco, D4TA FL0W, Prometheus/Loki
                       ├──logs────► Loki (base, 180d, no ruler)
                       │  pod logs via K8s API + sshd journal
                       ▼
srv0 base: Grafana ──queries──► Prometheus + Loki
              │
              └──alert rules/contact point──► ntfy

srv0 platform: Vector ──per-event log notifications──► ntfy
srv0 platform: kube-state-metrics (scraped by Alloy)
vps0: Vector + Uptime Kuma + CrowdSec; preboot goes direct to ntfy.sh
```

## What runs where

| Host | Component | Role |
|---|---|---|
| srv0 `base` | Grafana, Prometheus, Loki, ntfy | Dashboards, metrics/log stores, alert evaluation, notifications |
| srv0 `platform` | Alloy, kube-state-metrics, Falco, Vector | Collection, Kubernetes object metrics, security events, per-event notifications |
| srv0 `apps-privileged` | OpenCanary, D4TA FL0W | HostPort honeypot posting to public `ntfy.sh`; FL0W metrics scraped by Alloy |
| vps0 | Vector, public-exposure watch, Uptime Kuma, CrowdSec | Edge/log notifications and external watchdog |

## Metrics and logs on srv0

- **Grafana Alloy** runs as a single DaemonSet in `platform`. It exposes host
  metrics through its embedded `node_exporter`, scrapes kubelet/cAdvisor and
  the configured platform/Service endpoints, and remote-writes everything to
  Prometheus. It also gathers pod logs through the Kubernetes API and reads the
  host `sshd` journal, pushing both to Loki. Pod logs include a `workload` label
  derived from the pod controller so the logs dashboard shows all replicas of an
  app together.
- **Prometheus** is a standalone single-instance metrics store on a
  `local-apps` PVC (90-day retention, 30-second scrape interval). It has no
  Alertmanager or alert rules; its only ingestion path is Alloy remote-write.
- **kube-state-metrics** runs in `platform` with the Secrets collector disabled
  so its ClusterRole cannot read Secret data.
- **Loki** runs SingleBinary with filesystem storage on `nfs-apps`, 180-day
  retention and bounded query limits. It has no ruler; Grafana evaluates log
  alert rules by querying Loki.
- **Falco** runs modern eBPF with CRI pod enrichment and no cluster-wide
  Kubernetes RBAC. Its custom rules live in `chart/files/falco-custom-rules.yaml`.
  Alloy scrapes its metrics Service. Falco cannot see syscalls inside Kata guests.

## Grafana, dashboards and alerting

Grafana is managed by the `grafana-community/grafana` chart with Authelia
OIDC-only login, a `local-apps` PVC and provisioned Prometheus/Loki datasources.
There is no Prometheus Operator, `ServiceMonitor`, `PodMonitor`, or
`PrometheusRule` in this stack.

- **Dashboards:** upstream dashboards are downloaded into Grafana's PVC at pod
  start from pinned GitHub/Grafana.com URLs; no upstream dashboard JSON is
  vendored here. Only the repo-owned `Kubernetes / Logs` dashboard is mounted
  from Git. Removing a downloaded entry does not delete its old file from the
  PVC; the inline logs dashboard shadows any old file at its path.
- **Alert rules:** live in `chart/files/alerting/grafana-rules.yaml` and are
  mounted as Grafana file provisioning. The curated groups cover node health,
  storage, certificates, workloads, jobs, Falco degradation and Falco log
  events. Expressions return 1 while firing; the threshold condition alerts
  above 0. Prometheus evaluates no rules itself; recording rules are not used.
- **Delivery:** `grafana-contactpoints.yaml` configures one webhook contact point
  to the in-cluster ntfy Service using `?template=grafana` and a write-only
  bearer token from the `grafana-env` Secret. `grafana-policies.yaml` groups by
  alert name and namespace. There is no Alertmanager and no inhibition.
- **Provisioning caveat:** file provisioning creates/updates rules, but removing
  an entry from the file does not automatically delete the old Grafana rule.
  Remove it explicitly from Grafana if a rule is retired.

## ntfy and per-event notifications

Self-hosted notifications are consolidated on `srv0_services_notifications`
(Grafana alerts, Vector, Renovate, VPN, D4TA home relay) and
`vps0_services_notifications` (Vector). Public `ntfy.sh` topics are shared by
OpenCanary, vps0 preboot, and Uptime Kuma
(`<NTFY_SH_PUBLIC_SITE_TOPIC>`). Anyone who knows a public topic can read/write
it; self-hosted ntfy uses access control.

**Vector stays deliberately separate** for stateless per-event notifications that
alert rules cannot reproduce: Authelia successful logins, Traefik geoblock
allowed clients (with 24-hour per-IP dedupe), SSH logins on both hosts, and the
vps0 preboot handshake. Alert rules are stateful, grouped and repeated, so they
are not used for these streams. Vector reads only the selected pod logs plus
host journal, and its vps0 copy posts preboot handshakes directly to public
`ntfy.sh` because srv0 may be down.

## Other alert paths and detection

- **Renovate** runs in `base` and posts PR summaries via ntfy; failure and
  freshness are covered by Grafana alert rules.
- **D4TA FL0W** notifies task failures natively via the D4TA home relay to ntfy;
  Grafana only catches stale scheduled tasks.
- **Remote-access `conn-notify`** posts VPN connection events to ntfy.
- **CrowdSec** enforces decisions; it does not send ntfy notifications.
- **OpenCanary** posts to the shared public `ntfy.sh` site topic.
- **Uptime Kuma** on vps0 checks Grafana/ntfy from outside srv0 and notifies via
  the shared public `ntfy.sh` site topic; monitors live in runtime state.
- **Falco** events are in Loki; Grafana evaluates the log alert rules and sends
  notifications through ntfy. Use the `falco-exception-triage` skill/playbook
  for noisy events.

## "Why didn't I get an alert?"

1. Did the source emit the event or metric? Check app logs or Grafana Explore.
2. Did Alloy collect and forward it? Check the Alloy DaemonSet logs, Prometheus
   targets, and Loki ingestion.
3. Did the Grafana rule evaluate? Check Alerting → Alert rules and the Grafana
   server logs; remember rule intervals and `for` periods.
4. Did Grafana notify? Check the rule state, contact point, the `grafana-env`
   Secret, ntfy logs and NetworkPolicy.
5. If srv0 or Grafana is down, Uptime Kuma should alert through the external
   fallback. A Grafana outage stops all stateful alert evaluation.

Inspection commands and exact component references are in
[Observability reference](../reference/observability.md) and
[Inspect and troubleshoot](../how-to/inspect-and-troubleshoot.md).

### Why it is built this way

- **One collector, one evaluator:** Alloy collects metrics and logs; Grafana
  owns dashboards and all stateful alerting, removing the Prometheus Operator,
  Alertmanager and Loki ruler. See
  [decision 0024](../decisions/0024-grafana-native-observability-stack.md).
- **Vector stays separate:** per-event login/geoblock/preboot notifications need
  immediate, ungrouped delivery not provided by stateful alert rules. See
  [decision 0022](../decisions/0022-vector-log-notifications.md).

---

**Previous:** [Edge, TLS, and auth](06-edge-tls-and-auth.md) · **Next:** [Security and lessons](08-security-and-lessons.md)
