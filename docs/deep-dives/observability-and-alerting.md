# Observability, logging, and alerting

Back to [docs index](../README.md).

This page explains how the homelab collects metrics and logs on `srv0`, turns them into Grafana alerts, ships selected log events through `logtfy`, and delivers notifications through self-hosted `ntfy` or the public `ntfy.sh` fallback. It assumes you know containers, Kubernetes, and AWS, but not Alloy, Prometheus/Loki provisioning, `logtfy`, `ntfy` fallback topics, Falco, or CrowdSec routing.

## The one-sentence version

Alloy scrapes metrics and tails pod logs on `srv0` into Prometheus and Loki; Grafana evaluates file-provisioned alert rules and webhooks into self-hosted `ntfy`; `logtfy` on `srv0`/`vps0` parses journal/container/pod logs and posts selected events to `ntfy` with a public `ntfy.sh` fallback; Uptime Kuma on `vps0` watches Grafana and `ntfy` from outside `srv0` so an outage can still reach a phone.

```text
                              srv0 (K3s)
┌────────────────────────────────────────────────────────────────────────────┐
│ platform: k8s-monitoring HelmChart → ConfigMaps + kube-state-metrics +     │
│   node-exporter; Alloy DaemonSets alloy-metrics/alloy-logs; Falco,         │
│   CrowdSec, infra-health-exporter                                          │
│        │ scrape/remote-write               │ tail /var/log → push          │
│        ▼                                   ▼                               │
│ base:  Prometheus :9090 (180d)        Loki :3100 (180d), both nfs-apps    │
│        └───────────────┬───────────────────┘                               │
│                        ▼                                                   │
│                 Grafana (file-provisioned rules)                           │
│                        │ webhook + write-only Bearer token                 │
│                        ▼                                                   │
│                 ntfy Service :3000  ──► subscribers / phone                │
│ apps: logtfy ──────────┘  (topic srv0_services_grafana etc.)              │
│ edge Traefik: ntfy.<SERVICES_DOMAIN> (public; CrowdSec + geoblock)       │
└────────────────────────────────────────────────────────────────────────────┘
          ▲                                   │
   vps0 (Compose) ── logtfy ──────────────────┘ publish (self-hosted ntfy)
   logtfy failure fallback → ntfy.sh <NTFY_FALLBACK_PREFIX>*
   public-exposure-watch → logtfy preboot instance
   Uptime Kuma → checks Grafana /api/health + ntfy /v1/health → ntfy.sh
```

There are **metrics**, **logs**, and **no traces** here: no Tempo/Jaeger/OpenTelemetry pipeline exists. Metrics are numbers over time in Prometheus; logs are timestamped text/JSON lines in Loki; traces would follow one request as parent/child spans across services.

---

## 1. What runs where

| Host | Component | Role |
|---|---|---|
| srv0 `platform` | `k8s-monitoring` HelmChart | Generates Alloy ConfigMaps; deploys `kube-state-metrics`, `node-exporter`. |
| srv0 `platform` | Alloy `alloy-metrics`/`alloy-logs` DaemonSets | Static upstream `alloy` releases consuming those ConfigMaps; scrape metrics → Prometheus, tail `/var/log` → Loki. |
| srv0 `platform` | Falco, CrowdSec, `infra-health-exporter` | eBPF syscall sensor; L7/IP security; NFS/Jellyfin health metrics. |
| srv0 `base` | Prometheus, Loki, Grafana, ntfy, egress-proxy, Authelia, cert-manager, Renovate | Storage, alert evaluation, notification service, strict egress proxy. |
| srv0 `apps` | `logtfy` | Reads pod logs via Kubernetes API + host journal hostPath PVC; publishes to ntfy. |
| srv0 `apps-privileged` | OpenCanary | HostPort honeypot; posts to an external `ntfy.sh` topic. |
| srv0 `edge` | Traefik DaemonSet | Public routes for `grafana`, `ntfy`, apps. |
| vps0 Compose | `logtfy`, `dockerproxy-logtfy`, `public-exposure-watch`, Uptime Kuma, Traefik, Authelia, CrowdSec, CrowdSec Web UI | Log watching, preboot line, external watchdog, public edge/security. |
| External | `ntfy.sh` | Public fallback topics, Uptime Kuma notifications, OpenCanary. |

Glossary: **scrape** = periodically fetch a `/metrics` text endpoint (default cadence here is usually 60s; some PodMonitors override, e.g. `infra-health-exporter` uses 30s). **Remote write** = Alloy pushes samples to Prometheus's `/api/v1/write`. **Retention** = how long data is kept. **ServiceMonitor / PodMonitor** = Kubernetes CRs telling a Prometheus-compatible scraper which Service/Pod/port to scrape. **RBAC** = ServiceAccount + Role/RoleBinding (namespace-scoped) or ClusterRole/ClusterRoleBinding (cluster-wide). **Webhook** = Grafana's HTTP POST to ntfy's publish URL. **Topic** = ntfy channel name; on public `ntfy.sh` anyone knowing the name can read/write. **Journal** = systemd's binary host log in `/var/log/journal`. **eBPF** = in-kernel programs observing syscalls without a kernel module. **ConfigMap** = non-secret Kubernetes config; **Secret** = base64 Kubernetes secret mounted or injected as env. NetworkPolicy/PSA context: `docs/reference/platform.md`, `docs/deep-dives/network-policies-and-egress.md`, `docs/reference/security.md`.

---

## 2. Metrics and logs on srv0

### 2.1 k8s-monitoring and static Alloy collectors

`targets/srv0/k3s-base/templates/monitoring.yaml` installs upstream `k8s-monitoring` `4.6.3` as a `HelmChart` CR in `platform`: destinations `http://prometheus.base.svc.cluster.local:9090/api/v1/write` and `http://loki.base.svc.cluster.local:3100/loki/api/v1/push`; cluster metrics (kubelet/cAdvisor, KSM, API server, CoreDNS), host metrics, pod logs, self-reporting, `prometheusOperatorObjects`; `telemetryServices` deploys `kube-state-metrics` and `node-exporter`.

**The Alloy operator is disabled** (`alloy-operator.deploy: false`, RBAC creation off) so an operator upgrade cannot recreate the upstream chart's cluster-wide Secret-reading ClusterRole. `k3s-base/Chart.yaml` instead depends on the upstream `alloy` chart twice, aliases `alloy-metrics`/`alloy-logs` (`1.16.1`, image tag `v1.22.0`). Both are DaemonSets in `platform`, share ServiceAccount `srv0-alloy` with token automount, bind discovery-only ClusterRole `srv0-alloy-collector` (`templates/alloy-rbac.yaml`: pods/services/endpoints/endpointslices/ingresses/namespaces/events/replicasets/nodes, `pods/log`, ServiceMonitor/PodMonitor CRs, `/metrics`; **no Secrets, no RBAC writes**), consume generated ConfigMaps `k8s-monitoring-alloy-metrics` and `k8s-monitoring-alloy-logs` (`alloy.configMap.create: false`), and enable clustering. A config-reloader sidecar reloads config changes (AR-7).

`alloy-logs` mounts host `/var/log` read-only with SELinux `spc_t` because `container_t` cannot read host container logs even as root. `node-exporter` runs on the pod network (not hostNetwork), root + `spc_t` + `SYS_PTRACE` with read-only root/host mounts so its filesystem collector reads `/host/proc/1/mountinfo`; otherwise `node_filesystem_*` vanishes. `kube-state-metrics` uses `/readyz` liveness (its `/livez` probes the API server and causes restart storms) and drops the duplicate `:8081` target. NetworkPolicies: Alloy → node-exporter `:9100`, platform → KSM `:8080`; platform egress allows Alloy → Prometheus `:9090`, Loki `:3100`, kubelet `:10250` over `<LAN_CIDR>`, CoreDNS `:9153`, and app namespaces; `allow-alloy-cluster` allows memberlist TCP `12345` between Alloy pods (without it clustering cannot join and Prometheus rejects duplicate samples); `base`/`platform` ingress policies allow Prometheus/Loki from both.

What is scraped/tailed:

- **Cluster:** kubelet/cAdvisor, KSM, API server, CoreDNS; K3s embedded
  etcd/scheduler/controller-manager have no scrape endpoint. Default KSM/
  kubelet/cAdvisor allowlists are off for dotdc dashboards; node-exporter gets
  a `node` label and `node_uname_info.nodename` is rewritten to node name.
- **Pod logs:** `podLogsViaLoki` with `collector: alloy-logs` tails node
  `/var/log` (not `pods/log` API streams). Stream label `app` is the pod's
  `app.kubernetes.io/name`, falling back to `k8s-app`, `app`, and Job
  `job-name`; that is why Falco queries can filter `{namespace="platform",
  app="falco", container="falco"}`.
- **Operator objects:** discovered ServiceMonitors/PodMonitors, e.g.
  cert-manager controller (`cert-manager.yaml`), `infra-health-exporter`
  PodMonitor (`:9101`, nfsd threads + Jellyfin `/health` TTFB), Falco
  ServiceMonitor (`:8765`, job `falco-metrics`), D4TA FL0W PodMonitor
  (`:8085`).
- **Self-reporting:** Alloy's own health metrics go to Prometheus.

### 2.2 Prometheus, Loki, Grafana (`base`)

**Prometheus** — upstream chart `31.3.1` (app `v3.17.0`): one Deployment `prometheus`, existing 200Gi `nfs-apps` RWX PVC `prometheus-data-pvc`, `retention: 180d`, `web.enable-lifecycle` + `web.enable-remote-write-receiver` (Alloy is the only writer/scraper). **Alertmanager disabled** — Grafana evaluates alerts. KSM/node-exporter/pushgateway disabled here; all built-in Kubernetes scrape jobs disabled; RBAC creation off; ServiceAccount `default` with token automount off (no API credentials needed). Non-root `65534`, read-only root filesystem, `RuntimeDefault` seccomp, tier `xlarge`, CPU limit `1`. Service `prometheus.base.svc.cluster.local:9090`; `allow-prometheus-ingress` allows 9090 only from `base` and `platform`.

**Loki** — upstream chart `22.4.0` (app `3.7.11`) in `SingleBinary` mode (1 replica; scale-out components forced to 0), `auth_enabled: false`, filesystem storage on an `nfs-apps` PVC (PVC retained), `retention_period: 4320h` (180d, compactor-enforced, 2h delay), `max_query_length: 24h`, `query_timeout: 120s`, `max_query_parallelism: 1`, `querier.max_concurrent: 2` (comment estimates ~4GiB in the 10Gi volume at this rate). No Loki rules sidecar, ServiceMonitor, dashboards, or rules; gateway/canary/test off; ServiceAccount automount off. Service `loki.base.svc.cluster.local:3100`; `allow-loki-ingress` allows 3100 only from `base`/`platform`. Grafana's Loki datasource UID is pinned to `P8E80F9AEF21F6940` so provisioned rules keep resolving.

**Grafana** — native Deployment `grafana` in `monitoring.yaml` (image `grafana/grafana:13.4.0`, digest-pinned; the old `grafana` Helm release has been retired): ConfigMap `grafana` holds `grafana.ini`, datasources, and dashboard provisioning; admin Secret `grafana-admin-secret`; OIDC Secret `grafana-oidc-secret`; `disable_login_form: true` (OIDC-only UI; break-glass `grafana-cli admin reset-admin-password` in the pod); `skip_org_role_sync: true`; 5Gi `local-apps` RWO PVC, tier `xlarge`, SELinux `s0`, init containers fixing `grafana.db` mode `0640` and downloading dashboards; unified alerting enabled. Datasources: Prometheus `uid: prometheus` (default, `timeInterval: 1m`, matching the default 60s scrape cadence; some PodMonitors override it, e.g. `infra-health-exporter` at 30s) and Loki `uid: P8E80F9AEF21F6940`. Dashboards: dotdc Kubernetes v3.3.0, Loki Kubernetes Logs Grafana.com 15141, Falco drill-down Grafana.com 24355 (Prometheus; an older overview stays unmanaged due to an ID collision). Pod checksum annotations cover admin/OIDC secrets, alerting files, and ntfy contact-point inputs. Public route `grafana.<SERVICES_DOMAIN>` has `admin-ratelimit, crowdsec-bouncer, forwardauth-authelia, geoblock`; Authelia has one bypass for `^/api/health$` for Uptime Kuma.

---

## 3. Grafana alerting

### 3.1 Provisioning and contact point

Three files mount into `/etc/grafana/provisioning/alerting/`:

| File | Source | Why |
|---|---|---|
| `rules.yaml` | ConfigMap `grafana-alerting-rules` from `files/alerting/grafana-rules.yaml` | Mounted as a file so Helm never interprets Grafana `$labels` templates. |
| `policies.yaml` | ConfigMap `grafana-alerting-policies` from `files/alerting/grafana-policies.yaml` | Notification policy tree. |
| `contactpoints.yaml` | Secret `grafana-alerting-contactpoints` in `monitoring.yaml` | Carries the ntfy write-only token; keeps it out of ConfigMaps. |

Contact point `ntfy` is a webhook POST to `http://ntfy.base.svc.cluster.local:3000/{{ .Values.TARGET }}_services_grafana?template=grafana` → `.../srv0_services_grafana?template=grafana`, with `authorization_scheme: Bearer`, `authorization_credentials: <NTFY_WRITE_ONLY_ACCOUNT_TOKEN>`, `disableResolveMessage: false` (resolution notices sent). ntfy's built-in `grafana` template formats the webhook payload into title/message.

Policy tree: receiver `ntfy`, `group_by: [alertname, namespace]`, `group_wait: 30s`, `group_interval: 5m`, `repeat_interval: 4h`. `alertname` is the rule title; `namespace` comes from the series when present (node rules have none), so same-rule alerts for a namespace batch and repeat every 4h while firing.

### 3.2 Rule semantics

All rules are in folder `Infra`, groups `node`, `storage`, `certs`, `jobs`, `security`, `workloads`, evaluated every `1m`. Each rule is **A** instant Prometheus/Loki query → **B** Reduce (`last`) → **C** Threshold `> 0`. PromQL comparisons use `bool`, returning `1`/`0` per series instead of filtering false results. Every rule sets `condition: C`, `noDataState: OK`, `execErrState: Error`, a pending `for` (1m–15m), severity, and summaries with Grafana `$labels` templates.

- **Pending period (`for`):** the condition must stay true before firing; a
  short blip resets.
- **No-data/error:** `noDataState: OK` ignores missing series unless the query
  uses `absent()` (D4TA/Falco do). `execErrState: Error` produces
  Error/`DatasourceError` (`docs/reference/operations.md`).
- **Labels and `$labels`:** Grafana preserves series labels on alert
  instances, so summaries and the default label-inclusive body name the node,
  pod, job, certificate, or task.

### 3.3 Rules

| Group | Rule (UID) | Query / condition | Pending / severity |
|---|---|---|---|
| node | `NodeIoPressure` (`infra-node-io-pressure`) | `rate(node_pressure_io_waiting_seconds_total[5m]) > bool 0.2` | 10m / warning |
| node | `FilesystemSpaceLow` (`infra-filesystem-space-low`) | root avail/size ×100 `< bool 15` | 15m / warning |
| node | `NodeUnhealthy` (`infra-node-unhealthy`) | Ready true `< bool 1` OR Memory/Disk/PIDPressure true `== bool 1` | 5m / critical |
| storage | `PVCProblem` (`infra-pvc-problem`) | PVC phase `Lost` or `Pending` == bool 1 | 15m / critical |
| certs | `CertificateUnhealthy` (`infra-certificate-unhealthy`) | cert-manager ready `False` > bool 0 OR expiry minus now `< bool 1814400` (21 days) | 15m / critical |
| jobs | `RenovateDailyJobUnhealthy` (`infra-renovate-daily-job-unhealthy`) | failed Renovate job > 0 with active==0/not later completed, OR last successful > 93600s (26h) ago | 10m / warning |
| jobs | `D4TAScheduledTaskFailed` (`infra-d4ta-scheduled-task-failed`) | `absent(d4ta_jobs_task_last_run_ok{task=~"State Backups\|YTMusic.*\|Wine Game Saves"})` OR value `< bool 1` | 10m / critical |
| jobs | `D4TATaskStale` (`infra-d4ta-task-stale`) | State Backups/YTMusic Downloads older than 172800s (48h); Wine Game Saves older than 691200s (8d) | 15m / warning |
| security | `FalcoCriticalEvent` (`infra-falco-critical-event`) | Loki `{namespace="platform", app="falco", container="falco"} \| json \| priority=~"Emergency\|Alert\|Critical\|Error" \| label_format ... [5m]`, summed by namespace/pod/rule_name/proc_name | 1m / critical |
| security | `FalcoDetectionDegraded` (`infra-falco-detection-degraded`) | `absent(up{job="falco-metrics"})` OR `(1-up) > bool 0` OR `sum by (namespace,pod) (rate(falcosecurity_scap_n_drops_total[10m])) > bool 0` | 15m / warning |
| workloads | `KubeDeploymentUnavailable` | available/spec < 1, spec > 0, unless paused; namespaces apps, apps-privileged, base, kube-system, platform, system-upgrade | 10m / warning |
| workloads | `KubeStatefulSetUnavailable` | ready/desired < 1, desired > 0; apps, apps-privileged, base, platform | 10m / warning |
| workloads | `KubeDaemonSetUnavailable` | ready/desired < 1, desired > 0; apps, apps-privileged, base, kube-system, platform | 10m / warning |
| workloads | `KubeContainerProblem` | waiting reasons (CrashLoopBackOff, ImagePullBackOff, ErrImagePull, InvalidImageName, CreateContainerConfigError, CreateContainerError) OR >3 restarts/15m OR OOMKilled in last hour; excludes Job-owned pods on first two clauses | 10m / warning |
| workloads | `KubePodUnschedulable` | `kube_pod_status_unschedulable == bool 1` | 5m / warning |
| workloads | `KubeJobFailed` | failed > 0, not active/succeeded, created within 6h, excluding `renovate-daily-*` | 5m / warning |

`CertificateUnhealthy` covers cert-manager certs on srv0 (e.g. `edge-tls`), not vps0 Traefik `acme.json` certs. `FalcoCriticalEvent` ignores Warning/Notice priorities. `KubeContainerProblem` excludes Job pods because `KubeJobFailed` covers Jobs.

### 3.4 Provisioning caveats and testing

- **Edit files, not the UI** — provisioned rules are overwritten on rollout.
- **Removed rules are not pruned from an existing Grafana DB.** Deleting or
  renaming a rule in YAML leaves its old UID until deleted once via UI/API; a
  fresh PVC has no stale rules (`docs/reference/operations.md`).
- **UIDs are pinned** — changing datasource UID `prometheus` or
  `P8E80F9AEF21F6940` breaks rules. Config changes roll Grafana via checksums.

```bash
kubectl -n base logs deploy/grafana --since=5m | grep -iE 'provisioning|alerting|error'
kubectl -n base exec deploy/prometheus -c prometheus-server -- \
  promtool check config /etc/config/prometheus.yml
kubectl -n base port-forward svc/grafana 3000:80
curl -s -u "admin:$GRAFANA_ADMIN_PASSWORD" \
  http://localhost:3000/api/prometheus/grafana/api/v1/rules | jq .
curl -s -u "admin:$GRAFANA_ADMIN_PASSWORD" \
  http://localhost:3000/api/alertmanager/grafana/api/v2/alerts | jq .
```

Use Grafana → Alerting → Contact points → `ntfy` → **Test** to prove delivery. End-to-end rule test: scale a low-impact app to 0, wait past its pending period, confirm the notification names it, then restore it. After a base deploy verify the Grafana rollout, provisioning log, and rule health.

---

## 4. ntfy

### 4.1 Deployment, server config, auth

`targets/srv0/k3s-base/templates/ntfy.yaml` defines ntfy in `base`:

- Deployment `ntfy` (1 replica, `Recreate` for the RWO `local-apps` PVC),
  label `app: ntfy`, `MY_UID` user/group, `allowPrivilegeEscalation: false`,
  tier `tiny`, image `binwiederhier/ntfy:v2.38.4` digest-pinned, args
  `["serve"]`; readiness `GET /v1/health`; Service `ntfy` port 3000.
- PVC `ntfy-pvc` 5Gi `local-apps`, `auto-backup: "true"`, mounted `/home/ntfy`;
  Secret `ntfy-server-config` mounted `/etc/ntfy` read-only; Secret
  `ntfy-auth` injected as `NTFY_AUTH_USERS`, `NTFY_AUTH_TOKENS`,
  `NTFY_AUTH_ACCESS`. Checksum annotations roll the pod on config/auth
  changes; the comment warns server config and auth file are read once at
  startup.

Rendered server config:

```yaml
base-url: "https://ntfy.<SERVICES_DOMAIN>"
cache-file: "/home/ntfy/cache.db"
attachment-cache-dir: "/home/ntfy/attachments"
behind-proxy: true
listen-http: ":3000"
auth-file: "/home/ntfy/user.db"
auth-default-access: deny-all
```

Traefik terminates TLS/public requests; ntfy listens plain HTTP `:3000` and trusts proxy headers (`behind-proxy: true`). Messages/auth/attachments live on the PVC. `deny-all` denies anonymous access; `auth-file` is required for that default. The server config sets `cache-file` and `attachment-cache-dir` (so ntfy's cache is enabled), but does not set `cache-duration`/`attachment-expiry-duration`; upstream ntfy defaults apply (12h cache / 3h attachment expiry at time of writing) — verify upstream docs for exact behavior.

```yaml
auth-users: "admin:<NTFY_ADMIN_PASSWORD_HASH>:admin,service:<NTFY_WRITE_ONLY_ACCOUNT_PASSWORD_HASH>:user"
auth-tokens: "service:<NTFY_WRITE_ONLY_ACCOUNT_TOKEN>"
auth-access: "service:*:write-only"
```

`admin` is an admin account (use it or another read-capable account to subscribe/read). `service` is a user whose bearer token can **publish** to any topic (`*`) but cannot **read/subscribe** — the shared write-only token for Grafana, logtfy, Renovate, CrowdSec, `conn-notify`, etc. Rotating `NTFY_WRITE_ONLY_ACCOUNT_TOKEN` requires redeploying every consumer (Grafana contact-point Secret, logtfy configs, Renovate/VPN Secrets, CrowdSec configs, sale-site Compose env, etc.). Template generation hints: token `tk_$(openssl rand -hex 16)`; fallback prefix `$(openssl rand -hex 16)_` (trailing `_` required); password hashes via `docker run --rm -it binwiederhier/ntfy user hash`. Never print/commit them.

### 4.2 Public route and ingress NetworkPolicy

`targets/srv0/k3s-edge/values.yaml` routes `ntfy` public to `base/ntfy:3000` with `[crowdsec-bouncer, geoblock, ntfy-ratelimit]`. Public `https://ntfy.<SERVICES_DOMAIN>` thus has CrowdSec + geoblock + rate limit (20/s burst 50) and **no Authelia forward-auth** because ntfy has its own auth (AR-14). `base` `allow-traefik-ingress` lets Traefik reach the pod.

Internal publishers also need ntfy's ingress policy `allow-notification-ingress` (port 3000), allowing: (1) `base` pod `k8s-app: crowdsec`; (2) `apps` pod `app: logtfy`; (3) `apps` pod `app: d4ta-home`; (4) `apps` pod `app: opencanary`; (5) `base` pod `app.kubernetes.io/name: grafana`; (6) `base` pod `app: renovate`; (7) `base` pod `app: remote-access-amneziawg`. A `podSelector` without a `namespaceSelector` matches only the policy's own namespace (`base`). Source discrepancies (verify live; do not assume behavior):

- **CrowdSec** on srv0 runs in `platform`, not `base`; `platform-egress.yaml`
  has `allow-crowdsec-ntfy-egress` LAPI→ntfy:3000, but the ingress selector
  lacks a `platform` namespaceSelector.
- **`remote-access-amneziawg`** runs in `platform` and is `hostNetwork: true`;
  the policy selects a `base` pod (hostNetwork CNI policy semantics are
  special). `docs/deep-dives/remote-access-vpn.md` describes the intended allow;
  `docs/deep-dives/network-policies-and-egress.md` flags it for live verification.
- **`d4ta-home`** and **OpenCanary** actually run in `apps-privileged`, not
  `apps`; OpenCanary also posts to `ntfy.sh`, not self-hosted ntfy.
- **`grafana`** and **Renovate** are in `base` and match their selectors.
- **`logtfy`** is in `apps` with `app: logtfy` and matches.

### 4.3 Topics and the ntfy.sh fallback

`logtfy` builds `topic = topicPrefix + ntfyTopic` from `defaultConfig` / `fallbackConfig`:

| Config | Host | Auth | Prefix |
|---|---|---|---|
| srv0 self-hosted (`ntfy_self`) | `http://ntfy.base.svc.cluster.local:3000` | Bearer write token | `<TARGET>_services_` → `srv0_services_` |
| vps0 self-hosted (`ntfy_home`) | `https://ntfy.home.<BASE_SERVICES_DOMAIN>` | Bearer write token | `${TARGET}_services_` → `vps0_services_` |
| fallback (`ntfy_official`) | `https://ntfy.sh` | none (`authHeader: null`) | `${NTFY_FALLBACK_PREFIX}` |

The vps0 `ntfy.home` URL travels through the public-exposure tunnel to srv0's ntfy. The fallback prefix **must end with `_`** so names read like `<prefix>logtfy` (`vps0_services_logtfy` self-hosted vs `<NTFY_FALLBACK_PREFIX>logtfy` on `ntfy.sh`). `ntfy.sh` topics are public; the random prefix acts as a secret. Subscribe on `ntfy.sh` to `<NTFY_FALLBACK_PREFIX>logtfy` (and `<NTFY_FALLBACK_PREFIX>traefik` if used) with no account; subscribe on self-hosted ntfy with a read-capable account (`service` is write-only). The fallback exists for when `srv0` (and self-hosted ntfy) is down, including LUKS preboot. Per `docs/deep-dives/public-exposure-tunnel.md` and `docs/reference/operations.md`, failed self-hosted logtfy delivery falls back to `ntfy.sh`; exact retry/backoff is inside the logtfy image.

**Grafana has no ntfy.sh fallback.** Its contact point only targets in-cluster ntfy; if Grafana or ntfy is down, Uptime Kuma on vps0 is the out-of-band alert. Exact publisher topics: Grafana `srv0_services_grafana`, Renovate `srv0_services_renovate`, VPN `srv0_services_vpn`, srv0 CrowdSec `srv0_services_crowdsec`, vps0 CrowdSec `vps0_services_crowdsec`.

---

## 5. Logtfy

`logtfy` is image `ghcr.io/imranr98/logtfy:latest@<digest>` on both hosts. Its source is not vendored here; exact matching/regex/retry internals are external, while deployment/permissions/config keys below are verifiable.

### 5.1 srv0 Deployment (`apps`)

From `targets/srv0/k3s-apps/templates/logtfy.yaml`:

- Deployment `logtfy` (1 replica), labels `app: logtfy` and
  `egress-proxy: "true"` (in `enforce` mode only proxied internet).
- ServiceAccount `logtfy-service-account` with token automount on (baseline
  exception: reads pod logs through the API).
- Namespaced `Role`/`RoleBinding` `pod-log-reader`/`pod-log-reader-binding` in
  `apps`, `base`, `kube-system`: only `pods` and `pods/log` `get/list/watch`;
  no ClusterRole, no Secret access.
- Secret `logtfy-config` key `logtfy.json` mounted `/logtfy/config.json`;
  JSON rendered by Helm define `logtfy.config` (token in `authHeader`);
  `checksum/logtfy-config` rolls the pod.
- PVC `external-exposed-node-syslog-pvc` (hostPath PV pinned
  `infra.local/external-exposed=true`, path `JOURNAL_DIR` default
  `/var/log/journal` from `host-volumes.yaml`/`_paths.tpl`) mounted read-only
  at `/var/log/journal`.
- Env `KUBE_API_SERVER=https://kubernetes.default.svc`,
  `PYTHON_IO_URING=0`; `allowPrivilegeEscalation: false`, drop `ALL`,
  `RuntimeDefault`, tier `small` + CPU limit `1`. No `runAsUser` set; comment
  says the image breaks non-root, so it runs as root.
- Egress: `envFrom` `egress-proxy-env` → strict Squid `:3128` at
  `egress-proxy.base.svc.cluster.local`. `NO_PROXY` includes `.svc`,
  `.cluster.local`, `ntfy`, cluster CIDRs, etc., so in-cluster ntfy HTTP is
  direct. `https://ntfy.sh` goes through strict Squid, allowed by
  `logtfy_dst dstdomain .ntfy.sh` + `http_access allow strict_port logtfy_dst`.
  Apps egress allows `base/ntfy:3000`; ntfy ingress matches apps/app=logtfy.

### 5.2 vps0 Compose

From `targets/vps0/compose/compose.yaml`:

- service `logtfy` (`hostname: $TARGET`, restart `unless-stopped`,
  `no-new-privileges`, 256M/0.5 CPU); mounts host
  `/var/log/journal:/var/log/journal:ro` and tmpfs
  `dockerproxy-logtfy:/socket/:ro`; `DOCKER_HOST=unix:///socket/docker.sock`;
- config `logtfy_config` inline Compose block rendered to
  `/logtfy/config.json` mode `0400`; Compose interpolates `${TARGET}`,
  `${BASE_SERVICES_DOMAIN}`, `${NTFY_WRITE_ONLY_ACCOUNT_TOKEN}`,
  `${NTFY_FALLBACK_PREFIX}` at deploy time (never print it);
- **no `networks:` entry** → only default Compose network; no proxy env,
  direct internet/public edge access; `depends_on: dockerproxy-logtfy`.

`dockerproxy-logtfy` is a dedicated `wollomatic/socket-proxy` (read-only, `cap_drop: ALL`, `no-new-privileges`, `user 65534:$DOCKER_GID`, tmpfs socket dir, read-only Docker socket). GET allowlist: `(/v1\..{1,2})?/(version|info|containers/json.*|events.*|containers/<id>/(json|logs).*)` plus `HEAD /_ping`: metadata + logs, separate from Dozzle (`logs|stats` only) and Traefik (`json` needed by its Docker provider; AR-13).

### 5.3 Configured modules

`modulesEnabledByDefault: false` in both configs; enabled modules/instances set `enabled: true`. (vps0's top-level `generic_logs` entry has no `enabled` field; its `moduleInstances[0]` sets `enabled: true`.)

| Host | Module / instance | `loggerArg` | Topic suffix | Meaning |
|---|---|---|---|---|
| srv0 | `ssh_logins` | omitted | `logtfy` | Host journal SSH login alerts. |
| srv0 | `authelia_logins_k8s` | `base` | `logtfy` | Authelia pod logs in namespace `base` via Kubernetes API; srv0 Authelia sets `log.level: debug`. |
| srv0 | `traefik_geoblock_allowed_requests_k8s` | `kube-system` | `traefik` | `defaultPriority: "1"`; allowed geoblock decisions. |
| srv0 | `traefik_accesslogs_custom_k8s` | `kube-system` | `logtfy` | `parserArg: "DownstreamStatus\":200,.*fmd.*requestAccess"` over JSON access logs. |
| vps0 | `ssh_logins` | `ssh` | `logtfy` | Journal unit `ssh` from mounted `/var/log/journal`. |
| vps0 | `authelia_logins` | omitted | `logtfy` | Docker-oriented Authelia login reader (vps0 Authelia debug). |
| vps0 | `generic_logs` instance `public_exposure_preboot` | `public-exposure-watch stderr2stdout` | `logtfy` | Watches `public-exposure-watch`; parserArg JSON regex `PREBOOT handshake`, title `Public exposure: preboot client online`, message `The LUKS-unlock tunnel just handshaked:`. |

The exact parsing of `loggerArg` and defaults when omitted live inside the logtfy image (logtfy source/docs are not vendored here), so treat the pattern descriptions above as inferred from the configured arguments rather than repo-verified behavior: the repo only supplies opaque strings such as `ssh`, `base`, `kube-system`, and `public-exposure-watch stderr2stdout`.

**Discrepancy:** srv0's Traefik modules use `loggerArg: "kube-system"` and RBAC includes `kube-system`, while the Traefik HelmChart targets `targetNamespace: edge` (`templates/traefik.yaml`). As written they look in the wrong namespace and lack a Role in `edge`; verify live and align config/ RBAC/comment. vps0 does not enable Traefik geoblock/accesslog modules at all.

### 5.4 Adding a module and debugging

To add one: copy the existing `loggerArg` style for the source you need (journal unit, Docker container, or `_k8s` namespace; exact syntax/defaults are defined by upstream logtfy, use existing entries as templates), add an entry under `moduleCustomization` with `enabled: true`, `ntfyTopic`, and `parserArg`/`defaultPriority` (or `moduleInstances`); for K8s add the namespace to the Role/RoleBinding loop in `logtfy.yaml`; ensure egress (srv0 in-cluster ntfy direct, `ntfy.sh` via `.ntfy.sh` ACL); deploy; subscribe to `topicPrefix + ntfyTopic`; test with a real line. Never hard-code personal tokens in templates — use value interpolation.

Debugging missing notifications:

1. **Source emitted?** `sudo docker logs public-exposure-watch --tail=20`,
   journal/sshd on host, or `kubectl -n <ns> logs <pod>`.
2. **Module/source match?** Inspect sanitized config (never print `authHeader`):
   ```bash
   kubectl -n apps get secret logtfy-config -o jsonpath='{.data.logtfy\.json}' \
     | base64 -d \
     | jq '{configs: [.ntfyConfig.configs[] | {id, host, hasAuth: (.authHeader != null)}],
            modules: [.moduleCustomization[] | {module, enabled, ntfyTopic, loggerArg, parserArg}]}'
   ```
   Check `loggerArg` against actual namespace/unit/container and RBAC
   (`kubectl auth can-i get pods/log -n <ns> --as=system:serviceaccount:apps:logtfy-service-account`);
   check journal PVC mount or dockerproxy logs/allowlist.
3. **logtfy logs:** `kubectl -n apps logs deploy/logtfy --tail=100` or
   `sudo docker logs logtfy --tail=100`; look for ntfy 401/403 (token), DNS/
   connection errors (NetworkPolicy/service/tunnel), or source read errors.
4. **ntfy reachable/authorized?** Check `kubectl -n base logs deploy/ntfy`,
   ingress selector caveats, and egress (apps→ntfy, or strict ACL `.ntfy.sh`
   + proxy env + `NO_PROXY` for fallback).
5. **Fallback/subscription:** preboot relies on subscribing to
   `<NTFY_FALLBACK_PREFIX>logtfy` on `ntfy.sh` (trailing `_`); check Squid
   allows `.ntfy.sh` for srv0 fallback. ntfy caching is enabled via
   `cache-file`/`attachment-cache-dir`; duration/expiry use upstream defaults
   (verify upstream docs), so older messages can expire before an offline
   subscriber reconnects.

The repo shows image pin, restarts, explicit enabling, and `defaultConfig`/`fallbackConfig`; module startup/stable/crash notifications and retry backoff are **not documented in this repo** (inside the image) — do not assume them without checking upstream logtfy source/docs.

---

## 6. Other alert sources

**Uptime Kuma (external watchdog).** `targets/vps0/compose/compose.yaml` runs Uptime Kuma 2.5.13 at `uptime.<CLOUD_SERVICES_DOMAIN>` (behind Authelia), state at `${COMPOSE_STATE_DIR}/uptime`. Per `docs/reference/operations.md`, it monitors `https://grafana.<SERVICES_DOMAIN>/api/health` and `https://ntfy.<SERVICES_DOMAIN>/v1/health` every 60s and notifies through `ntfy.sh`, independent of srv0; Grafana `/api/health` is an Authelia bypass. Monitor definitions/notification channels live in the runtime volume, not git, so exact checks/topic cannot be verified in source. It exists so an srv0/Grafana/ntfy outage is still reported; vps0 CrowdSec whitelists `172.19.0.0/24` internal monitors (`files/crowdsec/postoverflows/.../internal.yaml`).

**Renovate PR summary.** `renovate-daily` CronJob runs `files/renovate-run.sh`: Renovate, then best-effort `files/renovate-notify.js --since <start>` (notifier failure does not affect Job exit). It lists open `deps` PRs created/updated since start and POSTs JSON to `http://ntfy.base.svc.cluster.local:3000`, topic `srv0_services_renovate`, bearer token from Secret `renovate-ntfy-token`: single PR gets title/URL; multiple become `Renovate: N PRs opened or updated` with a Markdown list; zero PRs posts nothing. Renovate failures are covered by the Grafana job rule.

**Remote-access `conn-notify`.** `vpn.yaml` sidecar in `remote-access-amneziawg` (`hostNetwork`, `ClusterFirstWithHostNet` resolves ntfy). `files/ra-amneziawg-notify.sh` runs `awg show` every 30s, treats a handshake within 240s as online, primes state on start (no re-alert on pod restart), applies 600s per-peer cooldown, resolves peer name from `# <client>` comments in `/wg/ra-amneziawg0.conf` (fallback `unknown`), and POSTs `Title: AmneziaWG on srv0`, body `<name> connected.` to `http://ntfy.base.svc.cluster.local:3000/srv0_services_vpn` with token from `remote-access-amneziawg-ntfy-token`. See `docs/deep-dives/remote-access-vpn.md`.

**CrowdSec notifications.** vps0's `crowdsec` container (LAPI + agent + AppSec; a separate `crowdsec_web_ui` container serves the UI) mounts `files/crowdsec/profiles.yaml`: IP remediation bans 672h (28 days) and notifies via `http_default`, posting JSON to `https://ntfy.home.<BASE_SERVICES_DOMAIN>/vps0_services_crowdsec` with bearer token, title `CrowdSec on vps0`, priority `min`. srv0's CrowdSec chart in `platform` (LAPI, agent DaemonSet, AppSec, separate `crowdsec-web-ui`, TLS via long-lived `crowdsec-root-ca` + cert-roll CronJob) has the same profile inline and `http.yaml` from Secret `crowdsec-lapi-configs`, posting to `http://ntfy.base.svc.cluster.local:3000/srv0_services_crowdsec`, title `CrowdSec on srv0`, priority `min` (remember the ntfy ingress mismatch in section 4.2).

**OpenCanary.** `targets/srv0/k3s-apps/templates/opencanary.yaml` runs in **`apps-privileged`** with hostPorts 21 FTP, 3306 MySQL, 5000 VNC, 8082 HTTP proxy, 9418 Git. Its WebhookHandler posts `%(message)s` to `https://ntfy.sh/<OPENCANARY_NTFY_SECRET_TOPIC>` (title `OpenCanary on srv0`, priority `high`); the topic comes from `OPENCANARY_NTFY_SECRET_TOPIC` (`openssl rand -base64 32` hint), no token. `opencanary-egress` is standalone: DNS to kube-dns + public TCP 443 with RFC1918 excluded; excluded from broad app policies, no proxy env, outside Authelia/CrowdSec. HostPort/LAN reachability has a live-verification caveat in `docs/deep-dives/network-policies-and-egress.md`.

---

## 7. Detection

### 7.1 Falco

`targets/srv0/k3s-base/templates/falco.yaml` installs upstream `falco` `9.2.2` (image `falco 0.45.2`) in `platform`: **modern eBPF** (`modern_ebpf`, `leastPrivileged: true`, CO-RE; nodes update kernels independently of K3s, so no per-kernel module build); SELinux `spc_t`; tolerates all nodes; only CRI socket `/run/k3s/containerd/containerd.sock`; `collectors.kubernetes.enabled: false` (no cluster-wide RBAC metacollector; CRI enriches namespace/pod); `tty: true` flushes each event immediately; `priority: notice`; `json_output: true`; `falcoctl.artifact.follow.enabled: false` with pinned `falco-rules:5` installed at start; custom rules from `files/falco/custom-rules.yaml`; metrics (`outputRule`, rule/kernel counters) + ServiceMonitor `interval: 60s` scraped by Alloy as job `falco-metrics` on `:8765`; `allow-falco-metrics-ingress` allows only `platform` Alloy pods.

Path: Falco writes JSON events to pod stdout → Alloy logs tails node `/var/log` and pushes to Loki with `namespace=platform, app=falco, container=falco` → Grafana `FalcoCriticalEvent` queries Loki, filters `priority=~"Emergency|Alert|Critical|Error"`, counts over 5m grouped by namespace/pod/rule/process, waits `for: 1m`, and uses the normal Grafana→ntfy contact point (`srv0_services_grafana`). `FalcoDetectionDegraded` separately watches missing `up{job="falco-metrics"}`, scrape down, and `falcosecurity_scap_n_drops_total` increases. Warning/Notice events do not fire `FalcoCriticalEvent`.

Custom rules/exceptions: rules can override `output` and append scoped `exceptions` (`name`, `fields`, `comps`, `values` rows, `override: {exceptions: append}`). The first rule replaces `Contact K8S API Server From Container` output to omit `command=%proc.cmdline` because command lines can carry bearer tokens/passwords (one logtfy curl invocation exposed a service-account token); it also appends an exception for `apps/logtfy-`. Existing exceptions are narrow by namespace/pod-prefix/process (and file path for file rules) for logtfy API polling, Immich postgres pg_isready/pg_dump/ pg_restore reading `/etc/shadow`, FlareSolverr chromedriver, legitimate API callers (Headlamp, Immich seed, CrowdSec cert-roll, helm-install, alloy-operator), FreshRSS cron shell, Home Assistant packet socket, Renovate containerbase node/helm, host dnf/dnf5 log rotation, system-upgrade apply binaries, `infra-health-exporter` httpd, host GDM/dnf5daemon/pkexec PAM reads. Added hostile-action WARNING rules: `Interactive Shell in Container` (execve shell with TTY in apps/base) and `Service Account Token Read` (open of projected SA token in apps, except expected API consumers). The custom-rules comment says Loki retains command lines 90 days, but Loki retention is 180 days (`4320h`), making redaction even more important.

Exception triage (`falco-exception-triage` skill; note its example commands still say `-n base`, but Falco runs in `platform`): preflight (`git status`, cluster, `kubectl -n platform get ds falco`) → collect from Loki via `.agents/skills/falco-exception-triage/scripts/falco-events.py` (redacts command lines, marks test pods, respects Loki's 24h query limit) → classify TEST/HOST/APP/INFRA/TRUE POSITIVE → propose narrow exception blocks and show them → apply only with consent, run `scripts/validate.sh srv0`, deploy with go-ahead → verify `schema validation: ok` in Falco logs, re-query the window for zero new excluded events, verify a true positive in a fresh pod. Never add global/tag-wide exceptions, never auto-suppress high-signal rules (reverse shell, miner, release_agent, memfd/fileless, kernel module, unexpected drop-and-execute), never suppress test pods automatically, never dump raw `output_fields`, never deploy without explicit go-ahead. Do not suppress rules to hide real activity; use the skill's scoped exception workflow only for reviewed false alarms.

### 7.2 CrowdSec and logtfy edge events

vps0's CrowdSec container tails `/var/log/traefik/access.log` and listens for AppSec on `0.0.0.0:7422`; Traefik's `crowdsec-bouncer` runs stream mode with AppSec. srv0's HelmChart runs LAPI/agent/AppSec in `platform`; the agent acquires `edge/traefik-*` pod logs; Traefik uses TLS LAPI `crowdsec-service.platform.svc.cluster.local:8080` and AppSec `crowdsec-appsec-service...:7422`. Web UIs are `crowdsec.<SERVICES_DOMAIN>` (srv0) and `crowdsec.<CLOUD_SERVICES_DOMAIN>` (vps0), behind the full edge stack; Web UI metrics ingress is explicitly allowed for agent/AppSec `:6060` and LAPI `:8080`/`:6060`. logtfy surfaces selected Traefik events only via its Traefik modules (section 5.3); remember the `kube-system` vs `edge` discrepancy. See `docs/deep-dives/edge-and-auth.md`.

---

## 8. End-to-end traces

### 8.1 Grafana metric alert → phone

Example: `CertificateUnhealthy` or `KubeContainerProblem`.

1. Alloy metrics scrapes the cert-manager ServiceMonitor or KSM every 60s and
   remote-writes to Prometheus.
2. Grafana evaluates the group every 1m: instant query with `bool` (1/0),
   Reduce last, Threshold `> 0`, pending 15m (cert) or 10m (container).
   Resolving sends a resolution message.
3. Firing alerts keep labels (namespace/name/pod/container), match policy
   `group_by [alertname, namespace]`, and after up to 30s `group_wait` POST
   the webhook to
   `http://ntfy.base.svc.cluster.local:3000/srv0_services_grafana?template=grafana`
   with Bearer write-only token; ntfy formats title/message via `grafana`
   template and `$labels` summary names the resource.
4. Phone ntfy app connected to `https://ntfy.<SERVICES_DOMAIN>` and subscribed
   to `srv0_services_grafana` with a read-capable account receives it; repeats
   every 4h while firing.
5. No ntfy.sh fallback from Grafana: if self-hosted ntfy is down the webhook
   fails; Uptime Kuma on vps0 detects `/v1/health` failure and alerts via
   ntfy.sh. If Prometheus is down, `execErrState: Error` yields
   `DatasourceError` through the same contact point. A stuck Grafana alert
   scheduler with healthy `/api/health` is an accepted gap
   (`docs/reference/operations.md`).

### 8.2 SSH login to vps0 → logtfy → ntfy

1. `sshd` on vps0 writes the login to journald (`/var/log/journal`).
2. vps0 logtfy mounts that journal read-only; `ssh_logins` has `loggerArg:
   "ssh"`, `ntfyTopic: "logtfy"`.
3. It matches the login (logic inside the image) and builds
   `vps0_services_+logtfy` = `vps0_services_logtfy` on default `ntfy_home`
   (`https://ntfy.home.<BASE_SERVICES_DOMAIN>`).
4. HTTPS reaches vps0 Traefik → public-exposure tunnel → srv0 Traefik `home.*`
   → `ntfy` Service; ntfy verifies the write-only token and publishes.
5. Read-capable subscriber sees it. If self-hosted publish fails (e.g. srv0
   down), fallback posts to `<NTFY_FALLBACK_PREFIX>logtfy` on `ntfy.sh` with
   no auth. srv0 SSH/Authelia logins use in-cluster `srv0_services_logtfy`
   (fallback `<NTFY_FALLBACK_PREFIX>logtfy` through Squid's `.ntfy.sh` ACL).

### 8.3 Preboot handshake → ntfy.sh fallback

1. The initramfs preboot client (`10.99.0.4`) handshakes with the vps0 tunnel
   hub; details in [Public-exposure tunnel](public-exposure-tunnel.md).
2. vps0 `public-exposure-watch` runs `watch.sh`: every 10s it reads the preboot
   peer's latest handshake, primes on first observation, applies a 30-minute
   cooldown, and prints `PREBOOT handshake:
   public-exposure-preboot-client-wg online`.
3. vps0 logtfy `generic_logs` instance `public_exposure_preboot` watches
   `public-exposure-watch stderr2stdout`, matches `PREBOOT handshake`, applies
   configured title/message, targets suffix `logtfy`.
4. It first tries `vps0_services_logtfy` at `ntfy.home`. During preboot
   srv0/K3s/ntfy are down, so that fails and logtfy posts to `ntfy.sh` topic
   `<NTFY_FALLBACK_PREFIX>logtfy` with no auth.
5. The phone must subscribe to that public topic on `ntfy.sh`; keep the
   trailing `_` in the prefix.

### 8.4 Falco critical event → Loki → Grafana → ntfy

1. A syscall matches a Falco rule with priority
   Error/Critical/Alert/Emergency; modern eBPF captures it, CRI adds
   namespace/pod/container, Falco writes JSON to stdout (`tty: true` flushes).
2. Alloy logs tails node `/var/log` and pushes to Loki with
   `namespace=platform, app=falco, container=falco`.
3. Grafana `FalcoCriticalEvent` queries Loki over 5m, filters
   `priority=~"Emergency|Alert|Critical|Error"`, maps fields to
   namespace/pod/rule_name/proc_name, thresholds > 0 after `for: 1m`, fires
   with a summary naming them.
4. Notification uses the normal policy/contact point to
   `srv0_services_grafana` on self-hosted ntfy with the write-only token →
   phone. `FalcoDetectionDegraded` independently watches sensor health/drops.

---

## 9. Troubleshooting: "why didn't I get an alert?"

1. **Source emitted/matched?** Check Prometheus/Explore for the series or Loki
   for the line with expected labels. For Falco, confirm priority is in the
   rule filter. For logtfy, confirm the line exists and `loggerArg` matches.
2. **Collectors healthy?** Alloy pods running, clustering joined (TCP 12345),
   `/var/log` mount and `spc_t` intact, Alloy RBAC intact,
   Alloy→Prometheus/Loki egress and store ingress intact. Check KSM/
   node-exporter/Falco targets and the Operations KSM `kubectl auth can-i ...
   list pods --all-namespaces` check (a stale Helm release once deleted this
   binding and froze workload metrics).
3. **Stores/datasources healthy?** Prometheus/Loki pods up, datasource UIDs
   `prometheus`/`P8E80F9AEF21F6940`, Loki query within 24h, no timeouts,
   Prometheus config passes `promtool`.
4. **Rule firing?** Check Grafana provisioning logs and rules API; verify the
   query in Explore; wait out `for`; check whether missing data is masked by
   `noDataState: OK` (unless `absent()`); check `execErrState: Error`;
   removed rules can leave stale UIDs.
5. **Policy/contact point?** Receiver `ntfy`, grouping `alertname`+`namespace`,
   30s wait/4h repeat; check `/api/alertmanager/grafana/api/v2/alerts`; check
   webhook topic `srv0_services_grafana`, Bearer token matches current service
   token, Secret mounted, no 401/403 in Grafana logs; use Test button.
6. **ntfy accepted/delivered?** Pod ready + `/v1/health`; startup-read
   auth/config mounted (token change needs ntfy roll); publisher allowed by
   `allow-notification-ingress` (namespace/selector caveats); ntfy logs show
   publish or auth rejection; phone connected to right server/topic with read
   access (write-only cannot read). Check `ntfy.sh` fallback prefix trailing
   `_` and subscription.
7. **Outage/fallback path?** Grafana has no ntfy.sh fallback; Uptime Kuma on
   vps0 covers srv0/Grafana/ntfy outages (runtime config not in git). Preboot:
   check `public-exposure-watch` line, container name, `ntfy.sh` subscription.
   vps0 self-hosted: tunnel up and `ntfy.home` reachable. srv0 self-hosted:
   apps→ntfy allowed; fallback: `.ntfy.sh` ACL, proxy env, `NO_PROXY`.
   Lifecycle: re-render/deploy the right release/target and restart consumers
   after token/`NO_PROXY` changes (`envFrom` does not hot-reload).

---

## 10. Inspecting live state (read-only)

Use `bash scripts/kubeconfig-unlock.sh` for kube access; admin kubeconfig stays root-only. Never read `config/` casually and never print Secrets/tokens/rendered `logtfy.json`.

```bash
# Health
kubectl -n base get helmcharts; kubectl -n platform get helmcharts
kubectl -n base get deploy,pods -l app.kubernetes.io/name=grafana
kubectl -n base get deploy,pods -l app.kubernetes.io/name=prometheus
kubectl -n base get sts,pods,svc -l app.kubernetes.io/name=loki
kubectl -n platform get ds,pods -l app.kubernetes.io/name=alloy-metrics
kubectl -n platform get ds,pods -l app.kubernetes.io/name=alloy-logs
kubectl -n platform get deploy,pods -l app.kubernetes.io/name=kube-state-metrics
kubectl -n base get deploy,pod,svc ntfy
kubectl -n platform get ds,pods falco
kubectl -n apps get deploy,pods logtfy
kubectl auth can-i --as=system:serviceaccount:platform:k8s-monitoring-kube-state-metrics \
  list pods --all-namespaces                                   # expect yes

# RBAC boundaries
kubectl auth can-i --list --as=system:serviceaccount:platform:srv0-alloy
kubectl auth can-i get secrets -A --as=system:serviceaccount:platform:srv0-alloy  # expect no
kubectl -n apps get role,rolebinding pod-log-reader pod-log-reader-binding
kubectl auth can-i get pods/log -n base --as=system:serviceaccount:apps:logtfy-service-account
kubectl auth can-i get pods/log -n edge --as=system:serviceaccount:apps:logtfy-service-account

# Logs and sanitized logtfy config
kubectl -n base logs deploy/grafana --since=5m | grep -iE 'provisioning|alerting|error'
kubectl -n base logs deploy/ntfy --tail=100
kubectl -n base logs deploy/egress-proxy --tail=100
kubectl -n platform logs ds/falco --tail=100
kubectl -n apps logs deploy/logtfy --tail=100
kubectl -n platform logs deploy/crowdsec-lapi --tail=100
kubectl -n apps get secret logtfy-config -o jsonpath='{.data.logtfy\.json}' \
  | base64 -d | jq '{configs: [.ntfyConfig.configs[] | {id, host, hasAuth: (.authHeader != null)}],
                     modules: [.moduleCustomization[] | {module, enabled, ntfyTopic, loggerArg, parserArg}]}'

# Grafana API (password from env; never log it)
kubectl -n base port-forward svc/grafana 3000:80
curl -s -u "admin:$GRAFANA_ADMIN_PASSWORD" \
  http://localhost:3000/api/prometheus/grafana/api/v1/rules | jq .
curl -s -u "admin:$GRAFANA_ADMIN_PASSWORD" \
  http://localhost:3000/api/alertmanager/grafana/api/v2/alerts | jq .

# Prometheus config/readiness, NetworkPolicy, Falco triage
kubectl -n base exec deploy/prometheus -c prometheus-server -- \
  promtool check config /etc/config/prometheus.yml
kubectl -n base port-forward svc/prometheus 9090:9090
kubectl -n base get netpol allow-notification-ingress -o yaml
python3 .agents/skills/falco-exception-triage/scripts/falco-events.py \
  --since 6h --priority Warning,Critical --format summary
```

On vps0:

```bash
sudo docker ps --filter name='logtfy|dockerproxy-logtfy|public-exposure-watch|crowdsec|uptime'
sudo docker logs logtfy --tail=100
sudo docker logs dockerproxy-logtfy --tail=100
sudo docker logs public-exposure-watch --tail=20
sudo docker logs crowdsec --tail=100
sudo docker logs uptime --tail=100
sudo docker inspect -f '{{json .Mounts}}' logtfy
sudo ls -ld /var/log/journal
```

Do not run `docker compose config` or print container env/`/logtfy/config.json` (contains token and fallback prefix).

---

## 11. File map and accidental-breakage risks

| Concern | File |
|---|---|
| k8s-monitoring, Prometheus, Loki, Grafana, alert ConfigMaps/Secret, NetworkPolicies | `targets/srv0/k3s-base/templates/monitoring.yaml` |
| Alloy dependencies/static DaemonSet values | `targets/srv0/k3s-base/Chart.yaml`, `values.yaml` |
| Shared Alloy ServiceAccount/ClusterRole/Binding | `targets/srv0/k3s-base/templates/alloy-rbac.yaml` |
| Grafana rules/policies | `targets/srv0/k3s-base/files/alerting/grafana-{rules,policies}.yaml` |
| ntfy Deployment/Service/PVC/auth/server/NetworkPolicy | `targets/srv0/k3s-base/templates/ntfy.yaml` |
| Public routes for ntfy/grafana | `targets/srv0/k3s-edge/values.yaml` |
| srv0 logtfy config/RBAC/Deployment/PVC mount | `targets/srv0/k3s-apps/templates/logtfy.yaml` |
| Host journal PV/PVC | `targets/srv0/k3s-base/templates/host-volumes.yaml`, `k3s-common/templates/_paths.tpl` |
| Proxy env/`NO_PROXY`/strict ACL | `targets/srv0/k3s-common/templates/_proxy.tpl`, `k3s-base/templates/egress-proxy.yaml`, `k3s-apps/templates/egress-proxy-env.yaml` |
| vps0 logtfy/proxy/Uptime Kuma/preboot watch | `targets/vps0/compose/compose.yaml`, `config_template/compose.env`, `compose/files/public-exposure/watch.sh` |
| Falco chart/metrics policy/custom rules | `targets/srv0/k3s-base/templates/falco.yaml`, `files/falco/custom-rules.yaml` |
| Falco triage skill | `.agents/skills/falco-exception-triage/SKILL.md` |
| OpenCanary honeypot/egress/webhook | `targets/srv0/k3s-apps/templates/opencanary.yaml` |
| CrowdSec srv0/vps0 | `targets/srv0/k3s-base/templates/crowdsec*.yaml`, `platform-egress.yaml`, `targets/vps0/compose/compose.yaml`, `compose/files/crowdsec/*` |
| VPN `conn-notify` | `targets/srv0/k3s-base/templates/vpn.yaml`, `files/ra-amneziawg-notify.sh` |
| Renovate runner/notifier | `targets/srv0/k3s-base/templates/renovate.yaml`, `files/renovate-{run.sh,notify.js}` |
| cert-manager metrics/health exporter | `targets/srv0/k3s-base/templates/{cert-manager,infra-health-exporter}.yaml` |
| Authelia log level/health bypass | `targets/srv0/k3s-base/templates/authelia.yaml`, `targets/vps0/compose/files/authelia/configuration.base.yml` |

Things that silently break observability if changed accidentally:

- **RBAC/bindings:** removing KSM/Alloy bindings (or a stale Helm uninstall
  deleting them) freezes metrics; removing `logtfy` pod/log Roles kills that
  source. Keep the Operations `kubectl auth can-i` check.
- **Alloy/stores wiring:** removing `allow-alloy-cluster` (12345) duplicates
  scrapes/rejects samples; removing Prometheus/Loki ingress, platform egress,
  ServiceMonitor/PodMonitor discovery, host `/var/log`, `spc_t`, or
  node-exporter root/`SYS_PTRACE` removes metrics/logs. Changing Prometheus/
  Loki PVCs, retention, Loki `max_query_length`, datasource UIDs, or deleting
  Grafana's PVC breaks history/rules. Do not enable Prometheus's own scrapes or
  Alertmanager without redesigning around Alloy+Grafana.
- **Grafana provisioning:** UI edits are overwritten; deleting/renaming YAML
  rules without pruning old UIDs leaves stale rules; removing Secret
  mounts/checksums skips rolls or leaks the contact-point token into a
  ConfigMap; changing group_wait/repeat_interval changes alert noise.
- **ntfy config/auth/topics:** rotating the write token without updating every
  consumer Secret/redeploy causes 401s; weakening `deny-all`/`auth-access`
  opens read/write access; startup-read config needs a pod roll; removing the
  public `ntfy` edge route breaks phone access and vps0 logtfy/CrowdSec
  publishing; changing `NTFY_FALLBACK_PREFIX` or its trailing `_` silently
  moves fallback alerts away from subscribers; repairing
  `allow-notification-ingress` requires matching publisher labels/namespaces on
  both egress and ingress.
- **logtfy:** aligning or breaking Traefik module `loggerArg: kube-system` vs
  actual `edge` namespace, removing journal PVC/affinity/`/var/log/journal`
  mount, changing root-UID image assumptions, or breaking
  `dockerproxy-logtfy` `/json|/logs` allowlist stops sources. Removing
  `.ntfy.sh` from `logtfy_dst`, removing `NO_PROXY` (cluster/ntfy), removing
  apps→ntfy egress, or removing `egress-proxy-env` breaks delivery paths.
- **Falco:** removing `spc_t`, CRI socket, `tty`, `json_output`,
  `priority: notice`, ServiceMonitor/`allow-falco-metrics-ingress`, or log
  labels breaks alerts/detection health. Removing the `output: replace`
  override leaks command lines/tokens into Loki; global/tag-wide exceptions or
  deleting scoped exceptions hide real signals. Never suppress rules to
  silence real activity; follow the triage skill and never verify from the
  excepted pod.
- **Watchdog/detection:** breaking Uptime Kuma's `/api/health` bypass or
  `/v1/health` check/volume removes out-of-band alerting; removing OpenCanary's
  standalone egress policy/topic secret breaks or exposes the honeypot;
  removing CrowdSec's `http_default`/egress stops CrowdSec notifications.
- **Secrets:** never print/commit tokens, rendered `logtfy.json`, Grafana/ntfy
  Secrets, client profiles, or raw Falco `output_fields`. Rotate the logtfy
  service-account token if old logs exposed it (the Falco query recipe notes
  this).
