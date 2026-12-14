# Operations

Day-to-day tasks: first boot, deploy, verify, update, back up, and maintain.
Configuration and secret layout live in [Configuration](configuration.md).

## First boot

Run on each machine:

```bash
bash scripts/prereqs.sh
bash scripts/init-config.sh srv0 --detect   # vps0/bigpc: omit --detect
```

Fill `config/<target>/` from its `config_template/` (see
[Configuration](configuration.md)). Then validate:

```bash
bash scripts/validate.sh srv0
bash scripts/validate.sh vps0
```

## Deploy

### srv0 — K3s

The admin kubeconfig is root-only. Open a session in one terminal:

```bash
bash scripts/kubeconfig-unlock.sh
```

In another terminal:

```bash
bash scripts/validate.sh srv0

# Official SUC controller. Idempotent; re-run when the pinned release changes.
# The base chart owns the Plans, so install the controller first.
SUC_VERSION=v0.21.1
kubectl apply --server-side --force-conflicts -f \
  "https://github.com/rancher/system-upgrade-controller/releases/download/${SUC_VERSION}/crd.yaml"
kubectl apply --server-side --force-conflicts -f \
  "https://github.com/rancher/system-upgrade-controller/releases/download/${SUC_VERSION}/system-upgrade-controller.yaml"
kubectl label namespace system-upgrade \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite
kubectl -n system-upgrade rollout status deployment/system-upgrade-controller --timeout=180s

helm upgrade --install srv0-base targets/srv0/k3s-base -n base --create-namespace \
  -f targets/srv0/k3s-base/values.yaml -f config/srv0/values.yaml \
  --dependency-update --timeout 15m

helm upgrade --install srv0-apps targets/srv0/k3s-apps -n apps --create-namespace \
  -f targets/srv0/k3s-apps/values.yaml -f config/srv0/values.yaml \
  --dependency-update --timeout 15m

# On a Traefik chart bump, before srv0-edge/base:
bash scripts/apply-traefik-crds.sh

helm upgrade --install srv0-edge targets/srv0/k3s-edge -n edge \
  -f targets/srv0/k3s-edge/values.yaml -f config/srv0/values.yaml \
  --timeout 10m
```

Apply the controller, then `base`, then `apps`, then `edge`. The controller
commands are idempotent and only need to run when `SUC_VERSION` changes; the base
chart owns the Plans. `srv0-base` is a normal Helm release; its release Secret in
`base` contains the rendered Secret values (accepted; see
[Security](security.md#accepted-risks)). `srv0-base` and `srv0-apps` build their
chart dependencies into the gitignored `charts/` directory; `validate.sh` does
this, and `--dependency-update` covers direct runs. `k3s-edge` has no
dependencies but needs the `edge` namespace from `srv0-base`.

The first `helm upgrade --install srv0-base` after a kubectl-applied state needs
`--take-ownership`; normal upgrades do not.

After a HelmChart upgrade, drop the installer identity the k3s helm-controller
leaves behind:

```bash
kubectl get helmcharts.helm.cattle.io -A -o json |
  jq -r '.items[] | [.metadata.namespace,.metadata.name] | @tsv' |
  while IFS=$'\t' read -r ns chart; do
    kubectl -n "$ns" get job "helm-install-$chart" \
      -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' |
      grep -qx True || continue
    kubectl -n "$ns" delete sa "helm-$chart" --ignore-not-found
    kubectl delete clusterrolebinding "helm-$ns-$chart" --ignore-not-found
  done
```

The completed `helm-install-*` Jobs stay; deleting one makes the controller
recreate the Job/SA/CRB trio.

Traefik is self-managed by `srv0-base`; the k3s addon is disabled in
`scripts/k3s-server-config-common.yaml`. The upstream chart's `crds/` installs
the CRDs on first install; Helm does not upgrade them, so run
`bash scripts/apply-traefik-crds.sh` before a Traefik chart bump. The edge
routing objects live in the separate `srv0-edge` release.

### Compose targets

Run from the repo root, on the target, with sudo:

```bash
# vps0
sudo docker compose \
  --env-file config/vps0/compose.env \
  -f targets/vps0/compose/compose.yaml \
  -f targets/vps0/compose/compose.private.yaml \
  --env-file targets/vps0/compose/.env \
  up -d --remove-orphans

# bigpc
sudo docker compose \
  --env-file config/bigpc/compose.env \
  -f targets/bigpc/compose/compose.yaml \
  --env-file targets/bigpc/compose/.env \
  up -d

# deck
sudo docker compose \
  -f targets/deck/compose/compose.yaml \
  --env-file targets/deck/compose/.env \
  up -d

# pc / rpi (no config env)
sudo docker compose \
  -f targets/pc/compose/compose.yaml \
  --env-file targets/pc/compose/.env \
  up -d
```

`srv0`'s public-exposure sidecar:

```bash
sudo docker compose \
  --env-file config/srv0/compose.env \
  -f targets/srv0/compose/compose.yaml \
  --env-file targets/srv0/compose/.env \
  up -d
```

Repeat the same flags for `ps`, `logs -f`, `down`, and `up -d <service>`.

### Verify

`helm upgrade` returning success is not enough; the `HelmChart` CRs install
asynchronously.

```bash
kubectl -n base get helmcharts
kubectl -n apps get helmcharts
for ns in base apps; do
  kubectl -n "$ns" get deploy,statefulset,daemonset -o name |
    while read -r r; do kubectl -n "$ns" rollout status "$r" --timeout=120s || echo "FAILED: $r"; done
done
kubectl get pods -A --no-headers | grep -vE 'Running|Completed' || echo "pods OK"
kubectl get --raw /readyz
kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | tail -20

# A stale Helm release uninstall once deleted this cluster-scoped binding and
# silently froze workload metrics. It must stay yes after every base deploy.
kubectl auth can-i --as=system:serviceaccount:platform:k8s-monitoring-kube-state-metrics \
  list pods --all-namespaces
```

After changing alerting, check Grafana provisioning and rule health (see
[Observability and alerting](#observability-and-alerting)).

## Egress proxy

`base/egress-proxy` is the explicit HTTP(S) forward proxy. Check it with:

```bash
kubectl -n base get deploy,pod,svc egress-proxy
kubectl -n base logs deploy/egress-proxy --tail=100
```

`EGRESS_PROXY_MODE` in `targets/srv0/k3s-base/values.yaml` controls the phase:

- `log-only` allows every HTTP/HTTPS destination on both listeners and keeps
  direct egress for all apps. Use it to observe dependencies.
- `enforce` applies the strict allowlist on `:3128`, allows arbitrary destinations
  on `:3129`, blocks telemetry, and removes direct egress from labelled proxies.

```bash
bash scripts/egress-report.sh 24h
```

The report maps Squid client IPs to app pods and prints `pod, domain, count`.
Add a missing strict-app domain to the matching ACL in
`targets/srv0/k3s-base/templates/egress-proxy.yaml`, deploy `srv0-base`, and
retest. The `egress-proxy-broad-env` ConfigMap points at `:3129`; native apps use
`infra.proxyEnvFromBroad`, chart apps use `infra.proxyEnvBroad`.

An app that ignores `HTTP_PROXY` in its own client needs the proxy settings in its
config; OIDC apps can also need a seed hook. `NO_PROXY` lists the public-exposure
hub and `BIGPC_HOST` explicitly because Node's EnvHttpProxyAgent does not treat
CIDR entries as host bypasses; restart native `envFrom` pods after changing the
list. HostNetwork apps and the honeypot stay direct. DNS filtering is not part of
this proxy.

## Updates

Renovate runs as the six-hourly `renovate-daily` CronJob in `base`. App repos
extend `renovate-preset.json`; non-major app updates auto-merge after the `test`
check, while majors wait on the Dependency Dashboard. Infra PRs are never
auto-merged; review, validate, merge, then deploy.

- On-demand Infra run: `bash scripts/renovate.sh infra` (uses the token in
  `config/srv0/values.yaml`).
- Image refs use immutable tags and digests. Channel-only packages are listed in
  `scripts/check-images.sh`; every ref must still carry a digest. Never hand-pin
  an app digest.
- After a Compose deploy that replaced an image, prune old images:
  `sudo docker image prune -af --filter until=336h`. The vps0
  `docker-image-prune.timer` does this monthly; Kubernetes uses kubelet GC.
- Tooling pins such as `HELM_VERSION` in `scripts/prereqs.sh` apply on the next
  `bash scripts/prereqs.sh` run on each machine; it upgrades an existing helm
  when the version differs. No cluster rollout applies them.
- K3s upgrades are handled by the `server-plan`/`agent-plan` in
  `targets/srv0/k3s-base/templates/system-upgrade.yaml`; the controller itself is
  installed from the pinned official Rancher release. Treat either version bump
  as a maintenance-window change and verify the HelmChartConfig customizations
  afterward.

See the `renovate-pr-ops` skill for the full PR/deploy workflow.

## Backups

The backup task runs on a schedule and keeps the newest two snapshots under
`state_backups/snapshots/<UTC timestamp>/` (`latest` points at the newest).
Snapshots contain `app-data`, `db-dumps`, `compose`, and a manifest. The
`auto-backup`/`backup.infra/exclude` label mechanics are in
[Platform: storage](platform.md#storage).

```bash
bash scripts/state-restore.sh list
bash scripts/state-restore.sh restore [snapshot] [--live]
bash scripts/state-restore.sh db <ns/pvc> [snapshot]
bash scripts/state-restore.sh compose srv0|vps0 [snapshot] [--live]
```

`restore` and `compose` stage by default; `--live` replaces data and may require
root. `restore --live` expects the apps stopped. `compose vps0` uses `VPS0_HOST`
(defaults to `PUBLIC_EXPOSURE_HOST` from `config/srv0/compose.env`) and
`SSH_KEY_FILE` (defaults to `~/.ssh/id_ed25519`); override them explicitly when
needed. Syncthing replicates selected data between `srv0`, `pc`, `bigpc`, and
`deck`.

For a Postgres restore drill, stage the snapshot and restore the dump into a
scratch database, not the live one. Use `pg_restore --clean --if-exists` with the
owning app stopped, then verify app startup, login, a write, and sequence health.
A stale sequence shows up as duplicate-key errors (for example when creating a
Nextcloud app password or notification).

## Maintenance

- **Node IP change**: `sudo bash scripts/update-node-ip.sh [--ip X] [--force]`.
  It updates the K3s node-ip config, etcd member peer URLs, flannel annotation, and
  waits for the cluster.
- **LUKS preboot**: `bash scripts/preboot.sh public-exposure|crypt-ssh` installs
  the initramfs unlock module. `public-exposure` uses the `pre0` tunnel key;
  `crypt-ssh` opens dropbear on the LAN.
- **Public-exposure keys**: `bash scripts/public-exposure-keygen.sh [--force]` on
  srv0. `--force` invalidates every client profile.
- **Remote-access clients**: `bash scripts/remote-access-client.sh <client>` on an
  unlocked host.
- **vps0 Authelia**: edit `config/vps0/authelia/` then run
  `bash scripts/render-vps0-authelia.sh` before deploying.
- **API audit log**: `sudo tail -f /var/lib/rancher/k3s/server/logs/audit.log`
  on srv0. It rotates locally (7 days / 7 files / 100 MiB) and is not shipped to
  Loki. Secret bodies are never recorded.
- **Secrets encryption**: `sudo k3s secrets-encrypt status` must report
  `Encryption Status: Enabled`. Back up
  `/var/lib/rancher/k3s/server/cred/encryption-config.json` with the server data
  dir; do not delete the key or the etcd snapshots cannot be restored.
- **NFS changes**: static PVs are immutable. Changing a `share` requires stopping
  the consuming app, deleting/recreating the PV/PVC, and re-deploying; data lives
  on the host paths. Test subdirectory mounts from the CSI node pod before
  switching. If the NFS server pod restarts or moves, restart the NFS client
  workloads (or reboot the node): existing hard mounts keep retrying the old
  endpoint even though the ClusterIP is stable.
- **Certificates**: `edge-tls` is re-issued on the next `srv0-edge` deploy after
  `EDGE_ROUTES` changes. The CrowdSec cert-roll CronJob handles its own leaf/CA
  rotation; its Role is limited to the five cert Secrets and four CrowdSec
  workloads.
- **Alerting**: edit `targets/srv0/k3s-base/files/alerting/grafana-rules.yaml` or
  `grafana-policies.yaml`, deploy `srv0-base`, then run the Grafana checks below.
  The contact point and ntfy token live in the
  `grafana-alerting-contactpoints` Secret created by `monitoring.yaml`. Do not
  edit provisioned rules in the Grafana UI; they are overwritten on the next
  rollout. File provisioning does not prune removed rules, so an existing
  Grafana DB (or restored backup) with old rule UIDs needs a one-time deletion
  of obsolete rules; a new PVC does not.
- **Falco exceptions**: use the `falco-exception-triage` skill; scope exceptions
  by namespace, pod prefix, process, and file where relevant. Never suppress a
  high-signal rule globally. Queries use Loki; Falco runs in `platform`.
- **Docker cleanup**: keep `targets/vps0/docker-prune` installed on vps0; pinned
  digests leave old images behind.

## Observability and alerting

### Metrics and logs

- **k8s-monitoring** (`platform`) renders Alloy ConfigMaps plus kube-state-metrics
  and node-exporter; Alloy scrapes metrics and tails pod logs into Loki.
- **Prometheus** (`base`) stores metrics with 180-day retention on `nfs-apps`.
- **Loki** (`base`) stores logs with 180-day retention on `nfs-apps`. Its Grafana
  data source UID is pinned in `monitoring.yaml` so provisioned rules resolve.
- **Grafana** (`base`) provides dashboards and is the alert evaluator; it uses
  Authelia OIDC.

Grafana is at `grafana.<SERVICES_DOMAIN>`. Prometheus and Loki are internal
Services; use Grafana Explore or `kubectl port-forward`.

### Alerting

- **Grafana unified alerting** evaluates rules from
  `targets/srv0/k3s-base/files/alerting/grafana-rules.yaml`, mounted into
  `/etc/grafana/provisioning/alerting/rules.yaml`.
- Summaries use Grafana `$labels` templates so every notification names the
  node, namespace/app, pod, task, job, or certificate that triggered it.
- `FalcoCriticalEvent` is a Loki query over Falco's JSON logs, grouped by
  namespace/pod/rule/process, so the alert names the affected pod. The metric
  `FalcoDetectionDegraded` still covers Falco sensor health and event drops.
- The contact point is a Grafana webhook to
  `http://ntfy.base.svc.cluster.local:3000/srv0_services_grafana?template=grafana`
  with the ntfy write-only token. The token is held in the
  `grafana-alerting-contactpoints` Secret, never in a ConfigMap. Ntfy's built-in
  `grafana` template turns the Grafana webhook payload into the notification
  title/message.
- The notification policy in `grafana-policies.yaml` groups by
  `alertname` + `namespace`, waits 30s, and repeats every 4h.
- The curated rule set covers node (`I/O pressure`, disk free, node health),
  storage (PVC Lost/Pending), certs (not Ready or expiring), jobs (Renovate,
  backup job failed/stale, D4TA scheduled task failed/stale), security (Falco
  critical events and detection health), and workloads (Deployment/StatefulSet/
  DaemonSet availability, container crash/restart/OOM, unschedulable pods,
  failed Jobs). Every rule uses the shared Reduce + Threshold pipeline; PromQL
  comparisons use `bool` so a zero-valued failure still crosses the threshold.

Check the live path in the Grafana UI at **Alerting → Alert rules / Contact
points**, or via the API:

```bash
kubectl -n base port-forward svc/grafana 3000:80
curl -s -u "admin:$GRAFANA_ADMIN_PASSWORD" \
  http://localhost:3000/api/prometheus/grafana/api/v1/rules | jq .
```

`GRAFANA_ADMIN_PASSWORD` is in `config/srv0/values.yaml`. After a base deploy,
verify provisioning and rule health:

```bash
kubectl -n base logs deploy/grafana --since=5m | grep -iE 'provisioning|alerting|error'
kubectl -n base exec deploy/prometheus -c prometheus-server -- \
  promtool check config /etc/config/prometheus.yml
curl -s -u "admin:$pass" \
  http://localhost:3000/api/alertmanager/grafana/api/v2/alerts | jq .
```

Use Grafana → Alerting → Contact points → `ntfy` → **Test** to verify delivery.
Scaling a low-impact app to 0 and waiting out its pending period is an
end-to-end rule test.

- **Uptime Kuma on `vps0`** is the external watchdog: it monitors
  `https://grafana.<SERVICES_DOMAIN>/api/health` and
  `https://ntfy.<SERVICES_DOMAIN>/v1/health` every 60s and notifies through
  ntfy.sh, independent of srv0. Grafana's `/api/health` is an Authelia bypass.
- **Logtfy** runs on `srv0` and `vps0`, tails journal/container/Traefik logs, and
  posts selected events to ntfy (SSH logins, Authelia logins, geoblock decisions,
  public-exposure handshakes).
- **public-exposure-watch** prints one line per preboot-client handshake so
  Logtfy can alert on a remote unlock. Because srv0 and its self-hosted ntfy are
  down during preboot, this alert arrives through the `ntfy.sh` fallback topic
  (`<NTFY_FALLBACK_PREFIX>logtfy`; keep the trailing `_` in the prefix), not the
  self-hosted `vps0_services_logtfy` topic. Subscribe to the fallback topic to
  see it.
- The Renovate CronJob posts a best-effort PR summary to ntfy after each run.

### Dashboards and operational UIs

| UI | Host | Notes |
|---|---|---|
| Grafana | `grafana.<SERVICES_DOMAIN>` | Authelia OIDC; dashboards and alerting |
| Headlamp | `k8s.<SERVICES_DOMAIN>` | Read-only Kubernetes UI via a scoped ClusterRole |
| Dozzle | `docker.<CLOUD_SERVICES_DOMAIN>` | vps0 container logs; read-only Docker socket proxy |
| Uptime Kuma | `uptime.<CLOUD_SERVICES_DOMAIN>` | External checks for srv0 Grafana/ntfy and vps0 apps |
| CrowdSec Web UI | `crowdsec.<SERVICES_DOMAIN>` / `crowdsec.<CLOUD_SERVICES_DOMAIN>` | LAPI dashboards on both edges |
| ntfy | `ntfy.<SERVICES_DOMAIN>` | Notification service for apps and alerts |

### Detection

- **Falco** is a modern-eBPF runtime sensor in `platform`. It watches syscalls
  (CrowdSec covers HTTP/L7), writes JSON events, and exposes metrics to Alloy.
  Custom rules live in
  `targets/srv0/k3s-base/files/falco/custom-rules.yaml`; the
  `falco-exception-triage` skill documents the exception workflow.
- **OpenCanary** is a hostPort honeypot in `apps` (`21/3306/5000/8082/9418`). It
  has a restricted egress policy and posts alerts to an external ntfy.sh topic;
  it is not part of the Authelia/CrowdSec edge.

If Grafana or ntfy is down, Uptime Kuma is the out-of-band alert. If Prometheus
is down, rules emit `DatasourceError` through Grafana. A stuck Grafana alert
scheduler with a healthy HTTP endpoint remains an accepted gap.

## Scripts

| Script | Where | Purpose |
|---|---|---|
| `prereqs.sh` | any machine | Packages, Helm, Docker, machine-fact `.env`, state dirs |
| `init-config.sh` | any machine | Copy config templates; `--detect` sets srv0 `MY_UID` |
| `validate.sh` | any machine | Deploy preflight: config, Helm render, image and security policy |
| `kubeconfig-unlock.sh` | srv0 | Temporary dev kubeconfig; root-only admin config stays 0600 |
| `k3s-server.sh` / `k3s-join.sh` | node | Provision/replace K3s nodes |
| `k3s-node-prep.sh` | node | Sysctls/firewall; called by the K3s scripts |
| `egress-report.sh` | any machine with kubectl | Squid client-IP → pod → domain report |
| `update-node-ip.sh` | srv0 | Node-IP/etcd/flannel update |
| `preboot.sh` | srv0 | Initramfs LUKS unlock |
| `public-exposure-keygen.sh` | srv0 | Tunnel keys + confs |
| `remote-access-client.sh` | unlocked host | Fetch an AmneziaWG client profile |
| `renovate.sh` | any machine | On-demand Renovate run |
| `repos.sh` | any machine | Repo list from `config/srv0/values.yaml` |
| `state-restore.sh` | srv0 | List/stage/restore backups |
| `check-images.sh` | any machine | Image pinning policy |
| `apply-traefik-crds.sh` | any machine with Helm | Re-render and apply pinned Traefik CRDs |
| `render-vps0-authelia.sh` | any machine | Render vps0 Authelia config from `config/` |
