# Observability and alerting

**Goal of this chapter:** understand how metrics/logs are collected, how alerts
are evaluated and delivered, and how security events reach you. **Time:** about
7 minutes.

This stack has metrics, logs, and no traces (no Tempo/Jaeger/OpenTelemetry
pipeline).

```text
srv0 platform: KSM + node-exporter + Falco + Fluent Bit (logs)
                      │ Prometheus scrapes        │ tail pod logs -> push
                      ▼                            ▼
srv0 base:      Prometheus :9090 (180d)      Loki :3100 (180d)  [nfs-apps]
                      └──────────────┬───────┘
                                     ▼
                       Grafana (file-provisioned rules)
                                     │ webhook + write-only token
                                     ▼
                       ntfy base :3000 -> subscribers
                                     ▲
vps0: logtfy / watchdogs / Uptime Kuma / CrowdSec ─┘ (plus ntfy.sh fallback)
```

## What runs where

| Host | Component | Role |
|---|---|---|
| srv0 `platform` | KSM, node-exporter, Falco, Fluent Bit | Official prometheus-community exporter charts; Fluent Bit tails `/var/log` → Loki |
| srv0 `platform` | Falco, CrowdSec, `infra-health-exporter` | Syscall security, edge security, NFS/Jellyfin health signals |
| srv0 `base` | Prometheus, Loki, Grafana, ntfy, egress-proxy, Authelia, cert-manager, Renovate | Stores, alerting, notifications, platform services |
| srv0 `apps` | `logtfy` | Reads pod logs via the API + host journal; posts selected events to ntfy |
| srv0 `apps-privileged` | OpenCanary | HostPort honeypot posting to an external ntfy.sh topic |
| vps0 | logtfy, public-exposure watch, Uptime Kuma, CrowdSec | Edge/log watching and external watchdog |

## Metrics and logs on srv0

KSM and node-exporter are deployed from their official prometheus-community
charts; Fluent Bit runs as a DaemonSet in `platform`. Prometheus scrapes
Kubernetes targets itself using a discovery-only ClusterRole (no Secrets, no
RBAC writes) and static jobs for the remaining exporters. Fluent Bit has a
metadata-only RBAC role (pods/namespaces get/list/watch) and no Secrets access.
See [decision 0018](../decisions/0018-native-prometheus-and-fluent-bit.md).

- **Prometheus** stores 180 days on an `nfs-apps` PV and scrapes API
  server/kubelet/cAdvisor plus static exporter jobs. Alertmanager is disabled;
  Grafana evaluates alerts.
- **Loki** runs SingleBinary with filesystem storage (NFS), 180-day retention,
  bounded query limits (24h max query length), and no ruler/dashboards.
- **Grafana** is a native Deployment with an OIDC-only UI (Authelia),
  local-apps PVC, and provisioned datasources/rules/policies/contact points.
  Break-glass local admin remains possible with `grafana-cli` inside the pod.
- **Falco** runs modern eBPF with CRI-based pod enrichment and no cluster-wide
  Kubernetes RBAC; custom rules live in `chart/files/falco-custom-rules.yaml`.
  Its metrics are scraped by Prometheus via a static job. It cannot see syscalls
  inside Kata guests.

## Grafana alerting

Rules and policies are files mounted at `/etc/grafana/provisioning/alerting/`;
the ntfy contact-point token is in a Secret. All rules use the same simple
pattern: instant query → reduce → threshold, with pending periods and
severities. They are grouped into:

- **node** — I/O pressure, low root disk, node/down/pressure unhealthy;
- **storage** — PVC lost/pending;
- **certs** — cert-manager not ready / expiring soon;
- **jobs** — Renovate freshness and D4TA scheduled task failures/staleness;
- **security** — Falco critical/warning events and Falco detection degraded;
- **workloads** — Deployments/StatefulSets/DaemonSets unavailable, container
  problems/restarts/OOM, unschedulable pods, failed Jobs.

Exact rule expressions are in `targets/srv0/chart/files/alerting/grafana-rules.yaml`
and summarized in [Observability reference](../reference/observability.md).
Key caveats:

- Edit files, not the Grafana UI; provisioned rules are overwritten.
- File provisioning does **not** prune removed rules from an existing Grafana
  database; delete old rule UIDs once via UI/API if you rename/delete one.
- Datasource UIDs are pinned; changing them breaks rule queries.
- `noDataState: OK` means missing series are ignored unless a rule explicitly
  uses `absent()`; datasource errors produce `DatasourceError`.
- Test delivery via Grafana → Alerting → Contact points → `ntfy` → Test.

## ntfy and logtfy

`ntfy` runs in `base` with local-apps storage, a write-only account token for
Grafana/other publishers, and per-user read credentials. It is exposed at
`ntfy.<SERVICES_DOMAIN>` on srv0 behind CrowdSec/geoblock/rate limit. Ingress
policy allows only the documented internal publishers (Grafana, logtfy, D4TA
FL0W, Renovate, CrowdSec LAPI, VPN notifier).

Topics follow a target/service pattern (`srv0_services_grafana`,
`srv0_services_renovate`, `srv0_services_vpn`, ...). On public `ntfy.sh`,
anyone who knows a topic name can read/write it; self-hosted ntfy uses access
control, with a public fallback prefix for preboot/edge-down cases. Rotate
tokens through the chart values/Secret and redeploy; do not hard-code tokens in
templates.

`logtfy` on srv0 reads pod logs through the Kubernetes API (scoped RBAC) and
host journal through a hostPath PVC; on vps0 it reads Docker/journal logs. It
publishes selected events (SSH logins, Authelia logins, Traefik geoblock/access
events, preboot handshake, etc.) to ntfy. Its parsing is configured through
`loggerArg`/`parserArg`/`moduleInstances`; upstream logtfy internals are not
vendored here, so verify a new module against a real log line. See
[decision 0015](../decisions/0015-least-privilege-secret-readers.md) for why
the collectors/RBAC are static.

## Other alert sources and detection

- **Renovate** runs every six hours in `base`, opens PRs, and sends a summary via ntfy
  when PRs were opened/updated. Failures are covered by a Grafana job alert.
- **Remote-access `conn-notify`** posts VPN connection events to ntfy.
- **CrowdSec** posts bans/decisions to ntfy; vps0 and srv0 have their own
  profiles. Its Web UI is exposed on each edge behind auth.
- **OpenCanary** is a standalone hostPort honeypot with restricted egress; it
  posts to an external ntfy.sh topic and is outside Authelia/CrowdSec.
- **Uptime Kuma** on vps0 is the external watchdog: it checks Grafana and ntfy
  health from outside srv0 and notifies via ntfy.sh. Its monitor definitions
  live in runtime state, not in Git.
- **Falco** alerts are delivered through Loki → Grafana rules. Use the
  `falco-exception-triage` skill/playbook for noisy events; keep exceptions
  narrow and path/target-scoped. Never suppress a high-signal rule globally.

## "Why didn't I get an alert?"

1. Did the source emit the event/series? Check app logs or Prometheus/Loki
   Explore.
2. Did the collector see it? Check Fluent Bit pods, `/var/log` mount, Falco
   metrics, Prometheus scrape targets, ingress/egress, and RBAC.
3. Did the rule fire? Check rule health in Grafana or the provisioned rules;
   remember pending periods and `absent()` usage.
4. Did ntfy receive/deliver it? Check Grafana contact point test, ntfy logs,
   topic/token, and NetworkPolicy.
5. If srv0/Grafana/ntfy is down, Uptime Kuma should alert through the external
   fallback. A stuck Grafana alert scheduler with a healthy `/api/health`
   remains an accepted gap.

Inspection commands and exact rule/component references are in
[Observability reference](../reference/observability.md) and
[Inspect and troubleshoot](../how-to/inspect-and-troubleshoot.md).

### Why it is built this way

- **Grafana-native alerting:** one evaluator and notification path instead of
  Prometheus Alertmanager plus a bridge; the external watchdog covers srv0
  outages. See [decision 0014](../decisions/0014-grafana-native-alerting.md).
- **Native Prometheus/Fluent Bit and scoped Cert rotation:** avoid broad
  Secret-reading controllers. See
  [decision 0015](../decisions/0015-least-privilege-secret-readers.md) and
  [decision 0018](../decisions/0018-native-prometheus-and-fluent-bit.md).

---

**Previous:** [Edge, TLS, and auth](06-edge-tls-and-auth.md) · **Next:** [Security and lessons](08-security-and-lessons.md)
