# Observability reference

Lookup details for metrics, logs, Grafana alerting, notifications, and
detection. For the walkthrough, read the
[Observability guide](../guide/07-observability-and-alerting.md).

## Collectors and stores

| Component | Location | Key contracts |
|---|---|---|
| `alloy` HelmChart | `chart/templates/base/observability/alloy.yaml` | Official Grafana Alloy chart in `platform`, DaemonSet. Collects pod logs via the Kubernetes API (node-filtered) and host `sshd` journal into Loki, host metrics via embedded `prometheus.exporter.unix`, and scrapes kubelet/cAdvisor, kube-state-metrics, cert-manager, Falco, CoreDNS, D4TA FL0W, Prometheus and Loki. All metrics remote-write to Prometheus with `cluster=k3s`/`k8s_cluster_name=k3s`. RBAC is read-only pods/nodes/namespaces/pods-log; host mounts are read-only `/var/log`, `/var/log/journal`, `/`, `/proc`, `/sys`. |
| `prometheus` HelmChart | `chart/templates/base/observability/prometheus.yaml` | Standalone `prometheus-community/prometheus` chart in `base`, official single-binary store in a Kata microVM (`runtimeClassName: kata-qemu-runtime-rs`): 90-day retention on `local-apps` (50Gi), remote-write receiver enabled, no scraping, no Alertmanager, no Prometheus Operator. ConfigMap `prometheus-config` is referenced through `server.configMapOverrideName: config`. |
| `kube-state-metrics` HelmChart | `chart/templates/base/observability/kube-state-metrics.yaml` | Official `prometheus-community/kube-state-metrics` chart in `platform`; Secrets collector excluded; scraped by Alloy on service port 8080. |
| `grafana` HelmChart | `chart/templates/base/observability/grafana.yaml` | Official `grafana-community/grafana` chart in `base`; Authelia OIDC-only, fresh `grafana-data` PVC on `local-apps` (distinct from the old kps `grafana` claim), Prometheus (`prometheus`) and Loki (`loki`) datasources, Grafana-managed file-provisioned alert rules/contact point/policy. |
| `loki` HelmChart | `chart/templates/base/observability/loki.yaml` | Official `grafana-community/loki` chart in `base`; SingleBinary filesystem on `nfs-apps`; 180d retention; no ruler and no Loki alert rules; chart dashboards/monitoring disabled. |
| Falco | `chart/templates/base/security/falco.yaml` | HelmChart in `platform`; modern eBPF; CRI pod enrichment without cluster-wide Kubernetes RBAC; custom rules from `chart/files/falco-custom-rules.yaml`; metrics Service `falco-metrics` is scraped by Alloy. |
| Vector | `chart/templates/base/observability/vector.yaml` | Native DaemonSet in `platform`; per-event notifications only (Authelia, Traefik geoblock, SSH); `spc_t` and read-only host log/journal mounts. |

Alloy discovers node addresses through the Kubernetes API, so it scrapes
kubelet/cAdvisor over the node LAN address (`:10250`) and remote-writes to
Prometheus over the internal Service. There are no ServiceMonitor/PodMonitor/
PrometheusRule resources and no Prometheus Operator CRDs.

## Grafana dashboards

The Grafana chart's built-in downloader fetches the six pinned dotdc
Kubernetes dashboards and the Falco Grafana.com dashboard into the `grafana`
PVC at pod start. Outbound HTTPS to GitHub/Grafana.com is required; a failed download
fails pod initialization. Renovate tracks `dotdcDashboardsVersion` and the
Falco Grafana.com revision URL in `renovate.json`.

The repo-owned logs dashboard (`chart/files/dashboards/kubernetes-logs.json`,
key `kubernetes-logs`, title `Kubernetes / Logs`) is mounted inline and filters
by namespace, `workload` and regex search. Removing a downloaded dashboard entry
does not delete its file from the PVC; the inline logs dashboard shadows any old
file at its path. Logs ingested before the `workload` label rollout lack that
label, so selecting a workload only matches newer logs (`All` still matches).

## Grafana alerting

Grafana owns all stateful alerting. There is no Alertmanager, no Loki ruler and
no inhibition.

- **Rules:** `chart/files/alerting/grafana-rules.yaml` is file-provisioned into
  Grafana (`alerting` chart value). Groups cover node health, storage,
  certificates, workloads, jobs, Falco detection degradation and Falco log
  events. Prometheus/Loki expressions return 0/1 and the threshold condition
  alerts when the reduced value is greater than 0; `noDataState: OK`,
  `execErrState: Error`. Prometheus itself evaluates no rules.
- **Contact point:** `chart/files/alerting/grafana-contactpoints.yaml` defines
  one webhook contact point `ntfy` to
  `http://ntfy.base.svc.cluster.local:3000/$NTFY_TOPIC?template=grafana`.
  Grafana env `NTFY_TOPIC` is `<platform.target>_services_notifications`; the
  write-only bearer token is `NTFY_WRITE_ONLY_ACCOUNT_TOKEN` from Secret
  `grafana-env`. Alerting provisioning interpolates both variables.
- **Policies:** `chart/files/alerting/grafana-policies.yaml` routes everything
  to `ntfy`, grouped by `alertname` and `namespace` (`group_wait: 30s`,
  `group_interval: 5m`, `repeat_interval: 4h`).
- **Provisioning caveat:** file provisioning creates and updates rules, but an
  entry removed from the file is not automatically deleted from Grafana's
  database. Delete retired rules explicitly in Grafana.
- **Per-event streams:** Authelia logins, Traefik geoblock and SSH logins are
  handled by Vector, not Grafana alert rules; alert evaluation is stateful and
  grouped, so it does not provide one immediate notification per event.
- **External watchdog:** Uptime Kuma on vps0 checks Grafana/ntfy from outside
  srv0 and notifies via the public `ntfy.sh` site topic. Datasource errors are
  reported by `execErrState: Error` when they affect an alert rule.

## ntfy and notifications

- ntfy runs in `base` with `local-apps` storage, a write-only account token for
  publishers, per-user read credentials, and topic access. It is exposed at
  `ntfy.<SERVICES_DOMAIN>` via srv0 edge with CrowdSec/geoblock/rate limit.
- Ingress allows only Grafana, Vector, D4TA home, Renovate, and the
  remote-access notifier.
- Public `ntfy.sh` topics: use the shared public site topic
  (`<NTFY_SH_PUBLIC_SITE_TOPIC>`) only for preboot/edge-down, OpenCanary, and
  Uptime Kuma.
- Rotate ntfy credentials/tokens through chart values/Secret and redeploy; do
  not hard-code tokens in templates.

`Vector` ([decision 0022](../decisions/0022-vector-log-notifications.md)) is
kept as the per-event log notification path: on srv0 its DaemonSet watches
Authelia/Traefik pod logs and host SSH journal and sends one ntfy request per
match to `srv0_services_notifications`; on vps0 Compose it watches SSH,
Authelia, and preboot-watch logs (`vps0_services_notifications`, with the
preboot handshake sent directly to public `ntfy.sh`). Alloy never sends ntfy;
Grafana alerting never handles per-event login notifications.

## Other alert paths

- **Renovate:** six-hourly CronJob posts opened/updated PR summary to
  `srv0_services_notifications`; failure/freshness covered by Grafana rules.
- **D4TA FL0W tasks:** failures notify natively through the D4TA home relay to
  `srv0_services_notifications`. Grafana keeps `D4TATaskStale` for missed/late
  scheduled runs.
- **VPN `conn-notify`:** posts connection events to
  `srv0_services_notifications`; primes state on start and uses a per-peer
  cooldown.
- **CrowdSec:** ban/decision notifications are disabled.
- **OpenCanary:** hostPort honeypot in `apps-privileged` with restricted egress;
  posts to the shared public `ntfy.sh` site topic.
- **Uptime Kuma:** external watchdog on vps0 checking Grafana/ntfy health from
  outside srv0, notifying via the shared public `ntfy.sh` site topic.

## Inspection and debugging

```bash
# kubectl unlocked in another terminal
kubectl -n base get deploy,sts,pod,svc prometheus grafana loki
kubectl -n platform get ds,pod,svc -l app.kubernetes.io/name=alloy
kubectl -n platform get deploy,pod,svc -l app.kubernetes.io/name=kube-state-metrics
kubectl -n base port-forward svc/prometheus 9090:9090
kubectl -n base port-forward svc/grafana 3000:80
kubectl -n base logs deploy/grafana --since=5m | grep -iE 'provisioning|alert|error'
kubectl -n platform logs ds/alloy --since=5m | grep -iE 'error|warn'
kubectl -n platform logs -l app.kubernetes.io/name=vector --tail=100
kubectl -n platform logs -l app.kubernetes.io/name=falco --tail=100
```

Prometheus targets: `curl -s http://127.0.0.1:9090/api/v1/targets`. Prometheus
rules are empty by design. Grafana alert rules and state:
`curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:3000/api/v1/provisioning/alert-rules`
and Grafana Explore for Loki/Prometheus. Grafana API checks need a separate
port-forward terminal and a password/token variable; see
[Inspect and troubleshoot](../how-to/inspect-and-troubleshoot.md).
`scripts/opencode-grafana-token.sh` creates the OpenCode Viewer token Secret.

## Known caveats

- Grafana is the single alert evaluator and dashboard UI. If Grafana or its
  scheduler is down, stateful alerts stop; the external Uptime Kuma watchdog
  covers Grafana/ntfy outages.
- Alloy scrapes kubelet/cAdvisor over the node LAN address (`:10250`) and needs
  the narrow egress rule in `egress-platform.yaml`. Alloy has read-only
  cluster RBAC for pods/nodes/namespaces/pods-log; kube-state-metrics excludes
  Secrets.
- Alloy runs as root with `spc_t` for host journal/node metrics and reads host
  `/var/log`, journal, `/proc`, `/sys` and `/` read-only; Vector retains host
  mounts for its notification rules.
- Falco host eBPF does not see syscalls inside Kata microVMs. Triage exceptions
  with the `falco-exception-triage` skill and keep them scoped.
- Grafana file provisioning does not prune removed alert rules; clean up
  retired UIDs explicitly.
