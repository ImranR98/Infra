# Observability and alerting

**Goal of this chapter:** understand how metrics/logs are collected, how alerts
are evaluated and delivered, and how security events reach you. **Time:** about
7 minutes.

This stack has metrics, logs, and no traces (no Tempo/Jaeger/OpenTelemetry
pipeline).

```text
srv0 platform: KSM + node-exporter + Falco + Fluent Bit + Vector (logs/events)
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
vps0: Vector / watchdogs / Uptime Kuma / CrowdSec ─┘ (preboot -> ntfy.sh direct)
```

## What runs where

| Host | Component | Role |
|---|---|---|
| srv0 `platform` | KSM, node-exporter, Falco, Fluent Bit, Vector | Official prometheus-community exporter charts; Fluent Bit tails `/var/log` → Loki; Vector sends selected per-event notifications |
| srv0 `platform` | Falco, CrowdSec, `infra-health-exporter` | Syscall security, edge security, NFS/Jellyfin health signals |
| srv0 `base` | Prometheus, Loki, Grafana, ntfy, egress-proxy, Authelia, cert-manager, Renovate | Stores, alerting, notifications, platform services |
| srv0 `apps-privileged` | OpenCanary | HostPort honeypot posting to an external ntfy.sh topic |
| vps0 | Vector, public-exposure watch, Uptime Kuma, CrowdSec | Edge/log watching and external watchdog |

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

## ntfy and Vector

`ntfy` runs in `base` with local-apps storage, a write-only account token for
Grafana/other publishers, and per-user read credentials. It is exposed at
`ntfy.<SERVICES_DOMAIN>` on srv0 behind CrowdSec/geoblock/rate limit. Ingress
policy allows only the documented internal publishers (Grafana, Vector, D4TA
home, Renovate, VPN notifier).

Self-hosted notifications are consolidated on `srv0_services_notifications`
(Vector, Grafana, Renovate, VPN, D4TA home relay) and
`vps0_services_notifications` (Vector); CrowdSec decisions do not post to ntfy.
On public `ntfy.sh`, OpenCanary, the vps0 preboot handshake, and Uptime Kuma
share one topic (`<NTFY_SH_PUBLIC_SITE_TOPIC>`, from `config/vps0/compose.env`
and kept in sync with `ntfy.shPublicSiteTopic` on srv0). Anyone who knows a
public topic name can read/write it; self-hosted ntfy uses access control.
Rotate tokens through the chart values/Secret and redeploy; do not hard-code
tokens in templates.

`Vector` ([decision 0022](../decisions/0022-vector-log-notifications.md))
publishes per-event log notifications: on srv0 its DaemonSet in `platform`
reads Authelia/Traefik pod logs through `kubernetes_logs` (metadata-only RBAC
for pods/namespaces/nodes, no Secrets) and host SSH journal through `journald`,
then posts one HTTP request per matching event to ntfy topic
`srv0_services_notifications`. On vps0 it reads the SSH journal and the
`authelia`/`public-exposure-watch` Docker logs; other vps0 events use
self-hosted ntfy topic `vps0_services_notifications` with retry buffering,
while the preboot handshake event is sent directly to the shared public
`ntfy.sh` site topic `<NTFY_SH_PUBLIC_SITE_TOPIC>` because srv0 is down at
that point. Geoblock keeps a 24-hour per-IP dedupe. Parsing is plain VRL
config in Git; verify new rules against real log lines. See
[decision 0015](../decisions/0015-least-privilege-secret-readers.md) for why
the collectors/RBAC are static.

## Other alert sources and detection

- **Renovate** runs every six hours in `base`, opens PRs, and sends a summary via ntfy
  when PRs were opened/updated. Failures are covered by a Grafana job alert.
- **Remote-access `conn-notify`** posts VPN connection events to ntfy.
- **CrowdSec** enforces decisions; vps0 and srv0 have their own profiles and
  Web UIs behind auth. It does not send ntfy notifications.
- **OpenCanary** is a standalone hostPort honeypot with restricted egress; it
  posts to the shared public `ntfy.sh` site topic and is outside Authelia/CrowdSec.
- **Uptime Kuma** on vps0 is the external watchdog: it checks Grafana and ntfy
  health from outside srv0 and notifies via the shared public `ntfy.sh` site
  topic. Its monitor definitions live in runtime state, not in Git.
- **Falco** alerts are delivered through Loki → Grafana rules. Use the
  `falco-exception-triage` skill/playbook for noisy events; keep exceptions
  narrow and path/target-scoped. Never suppress a high-signal rule globally.

## "Why didn't I get an alert?"

1. Did the source emit the event/series? Check app logs or Prometheus/Loki
   Explore.
2. Did the collector see it? Check Fluent Bit/Vector pods, `/var/log` and
   journal mounts, Falco metrics, Prometheus scrape targets, ingress/egress,
   and RBAC.
3. Did the rule fire? Check rule health in Grafana or the provisioned rules;
   remember pending periods and `absent()` usage.
4. Did ntfy receive/deliver it? Check Grafana contact point test, Vector HTTP
   sink logs/errors, ntfy logs, topic/token, and NetworkPolicy.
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
