# Operations

Back to [docs index](../README.md).

Day-to-day tasks: first boot, deploy, verify, update, back up, and maintain.
Configuration and secret layout live in
[Deploy and config flow](../deep-dives/deploy-and-config-flow.md#2-configuration-and-secrets-model).

## First boot

### Host prerequisites

Each machine must already be bootstrapped at the OS/user level before running
Infra setup. A separate device-provisioning repo can provide this, or install
manually:

- Docker Engine and the Compose v2 plugin (all Compose targets and the srv0
  public-exposure sidecar)
- packages: `git`, `curl`, `jq`, `yq`, `python3`, `openssl`, `rsync`, `acl`
  (`setfacl`), the target distro's NFS client package (`nfs-utils`/`nfs-common`),
  and `wireguard-tools`; optional `shellcheck`/`yamllint` for local validation
- Node.js/`npx` only if you run `scripts/renovate.sh` locally
- hostname matching the target name (`srv0`, `vps0`, etc.), with Docker enabled
  and systemd available

`scripts/prereqs.sh` verifies these prerequisites, installs/updates pinned Helm,
creates runtime state dirs and Compose facts/binds, and installs/enables the
`infra-compose.service` systemd unit for Compose targets.

Run on each machine:

```bash
bash scripts/prereqs.sh
bash scripts/init-config.sh srv0 --detect   # vps0/bigpc: omit --detect
```

Fill `config/<target>/` from its `config_template/` (see
[Deploy and config flow](../deep-dives/deploy-and-config-flow.md#2-configuration-and-secrets-model)).
Then validate:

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

# On first install and before any Traefik chart bump (before srv0-base):
bash scripts/apply-traefik-crds.sh

helm upgrade --install srv0-base targets/srv0/k3s-base -n base --create-namespace \
  -f targets/srv0/k3s-base/values.yaml -f config/srv0/values.yaml \
  --dependency-update --timeout 15m

helm upgrade --install srv0-apps targets/srv0/k3s-apps -n apps --create-namespace \
  -f targets/srv0/k3s-apps/values.yaml -f config/srv0/values.yaml \
  --dependency-update --timeout 15m

helm upgrade --install srv0-edge targets/srv0/k3s-edge -n edge \
  -f targets/srv0/k3s-edge/values.yaml -f config/srv0/values.yaml \
  --timeout 10m
```

Apply the controller, then `base`, then `apps`, then `edge`; delete in reverse.
See [Deploy and config flow](../deep-dives/deploy-and-config-flow.md) for the config/validation
pipeline, async `HelmChart` behavior, dependency charts, and update model. The
controller commands are idempotent and only need to run when `SUC_VERSION`
changes; the base chart owns the Plans. `srv0-base` is a normal Helm release; its
release Secret in `base` contains the rendered Secret values (accepted; see
[Security](security.md#accepted-risks)). `srv0-base` and `srv0-apps` build chart
dependencies into the gitignored `charts/` directory (`validate.sh` does this;
`--dependency-update` covers direct runs). `srv0-edge` has no dependencies but
needs the `edge` namespace from `srv0-base`.

The first `helm upgrade --install srv0-base` after a kubectl-applied state needs
`--take-ownership`; normal upgrades do not.

Kata microVM runtime (installed by node setup; update/reinstall with kubectl
unlocked):

```bash
bash scripts/kata-runtime.sh install srv0
kubectl get runtimeclass kata-qemu-runtime-rs
kubectl get node srv0 -L katacontainers.io/kata-runtime
```

`scripts/k3s-server.sh` and `scripts/k3s-join.sh` install Kata and label the
node by default (`--skip-kata` opts out). `scripts/kata-runtime.sh` pins Kata
Containers in `KATA_VERSION` (tracked by Renovate via a custom manager) and runs
the upstream `kata-deploy` per-node install/cleanup stages as privileged
`spc_t` Jobs in `kube-system`; it does not load a host SELinux policy module or
relabel host paths. After a merged `KATA_VERSION` PR, run `install` on every
Kata-labelled node and restart the microVM workloads; a merged PR alone does not
change the node runtime. `uninstall` removes the runtime, restarts K3s, and
removes the node label. The `srv0-base` chart owns the RuntimeClass and
`srv0-apps` opts the selected microVM workload pods in; K3s restarts in the CRI
stage, so expect a brief node NotReady interval.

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

Traefik is self-managed by `srv0-base` (k3s addon disabled); edge routing lives
in `srv0-edge`. Run `scripts/apply-traefik-crds.sh` before a Traefik chart bump;
see [Edge routing and authentication](../deep-dives/edge-and-auth.md).

### Compose targets

`scripts/prereqs.sh` installs and enables a per-host
`infra-compose.service` containing the target's Compose file, config env
(`vps0`/`bigpc`), machine-fact `.env`, and `vps0` private overlay. After
validating/rendering any changed config (and rerunning `scripts/prereqs.sh` if
the target's Compose files or overlays changed), deploy/update on the target:

```bash
bash scripts/validate.sh <target>
sudo systemctl restart infra-compose.service
sudo systemctl status --no-pager infra-compose.service
```

Inspect logs/containers with `sudo journalctl -u infra-compose.service` and
`sudo docker compose ... ps/logs` using the flags embedded in the unit. On
`vps0`, run `bash scripts/render-vps0-authelia.sh` before restarting the service
when Authelia config changes.

`srv0`'s public-exposure sidecar remains managed directly:

```bash
sudo docker compose \
  --env-file config/srv0/compose.env \
  -f targets/srv0/compose/compose.yaml \
  --env-file targets/srv0/compose/.env \
  up -d
```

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

`base/egress-proxy` is the explicit HTTP(S) forward proxy. Concepts, listeners,
ACLs, `EGRESS_PROXY_MODE`, `NO_PROXY`, and app exceptions are covered in
[Network policies and egress](../deep-dives/network-policies-and-egress.md). Check it with:

```bash
kubectl -n base get deploy,pod,svc egress-proxy
kubectl -n base logs deploy/egress-proxy --tail=100
bash scripts/egress-report.sh 24h
```

The report maps Squid client IPs to app pods and prints `pod, domain, count`.
Add a missing strict-app domain to the matching ACL in
`targets/srv0/k3s-base/templates/egress-proxy.yaml`, deploy `srv0-base`, and
retest. The `egress-proxy-broad-env` ConfigMap points at `:3129`; native apps use
`infra.proxyEnvFromBroad`, chart apps use `infra.proxyEnvBroad`. Restart native
`envFrom` pods after changing `NO_PROXY`. HostNetwork apps and the honeypot stay
direct; DNS filtering is not part of this proxy.

## Updates

Renovate runs as the six-hourly `renovate-daily` CronJob in `base`; the full
image-pinning and Renovate flow is in
[Deploy and config flow](../deep-dives/deploy-and-config-flow.md). Infra PRs are never
auto-merged: review, validate, merge, then deploy.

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
  as a maintenance-window change and verify the Plans/HelmChart CR values
  afterward (the repo has no `HelmChartConfig` resources).

See the `renovate-pr-ops` skill for the full PR/deploy workflow.

## Backups

The backup task keeps the newest two snapshots under
`state_backups/snapshots/<UTC timestamp>/` (`latest` points at the newest).
Layout, labels/exclusions, Syncthing replication, and restore semantics are in
[Storage and backups](../deep-dives/storage-and-backups.md).

```bash
bash scripts/state-restore.sh list
bash scripts/state-restore.sh restore [snapshot] [--live]
bash scripts/state-restore.sh db <ns/pvc> [snapshot]
bash scripts/state-restore.sh compose srv0|vps0 [snapshot] [--live]
```

`restore` and `compose` stage by default; `--live` replaces data, may require
root, and `restore --live` expects the apps stopped. `compose vps0` uses
`VPS0_HOST` (defaults to `PUBLIC_EXPOSURE_HOST` from `config/srv0/compose.env`)
and `SSH_KEY_FILE` (defaults to `~/.ssh/id_ed25519`). For a Postgres restore
drill, stage the snapshot and restore the dump into a scratch database, not the
live one; use `pg_restore --clean --if-exists` with the owning app stopped, then
verify app startup, login, a write, and sequence health.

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
- **NFS changes**: static PVs are immutable and stale hard mounts need client
  restarts; see [Storage and backups](../deep-dives/storage-and-backups.md#7-reliability-and-sharp-edges)
  for the change/restart procedure.
- **Certificates**: `edge-tls` is re-issued on the next `srv0-edge` deploy after
  `EDGE_ROUTES` changes. The CrowdSec cert-roll CronJob handles its own leaf/CA
  rotation; its Role is limited to the five cert Secrets and four CrowdSec
  workloads.
- **Alerting**: edit `targets/srv0/k3s-base/files/alerting/grafana-rules.yaml` or
  `grafana-policies.yaml`, deploy `srv0-base`, and check rule health (see
  [Observability and alerting](../deep-dives/observability-and-alerting.md)). Do not edit
  provisioned rules in the Grafana UI; file provisioning does not prune removed
  rules, so existing DBs with old rule UIDs need a one-time deletion of obsolete
  rules. The contact point and ntfy token live in the
  `grafana-alerting-contactpoints` Secret created by `grafana.yaml`.
- **Falco exceptions**: use the `falco-exception-triage` skill (Falco runs in
  `platform`); scope exceptions narrowly and never suppress a high-signal rule
  globally. See [Observability and alerting](../deep-dives/observability-and-alerting.md#7-detection).
- **Docker cleanup**: keep `targets/vps0/docker-prune` installed on vps0; pinned
  digests leave old images behind.

## Observability and alerting

The full pipeline (metrics, logs, Grafana alerting, ntfy topics/fallback, logtfy
modules, Falco) is in
[Observability and alerting](../deep-dives/observability-and-alerting.md). Day-to-day checks:

### Metrics and logs

`k8s-monitoring` renders Alloy/metrics agents; Prometheus and Loki keep 180 days
on `nfs-apps`; Grafana at `grafana.<SERVICES_DOMAIN>` (Authelia OIDC) evaluates
alerts. Prometheus/Loki are internal Services; use Grafana Explore or
`kubectl port-forward`.

### Alerting

Rules/policies live in `targets/srv0/k3s-base/files/alerting/` and mount into
`/etc/grafana/provisioning/alerting/`. The Grafana webhook posts to
`http://ntfy.base.svc.cluster.local:3000/srv0_services_grafana?template=grafana`;
the write-only token is in Secret `grafana-alerting-contactpoints` (template,
not ConfigMap). Use Grafana → Alerting → Contact points → `ntfy` → **Test** to
verify delivery; scaling a low-impact app to 0 and waiting out its pending
period is an end-to-end rule test.

Check live rules/alerts via the API:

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

Preboot alerts arrive through the `ntfy.sh` fallback topic
`<NTFY_FALLBACK_PREFIX>logtfy` (trailing `_`); see
[Public-exposure tunnel](../deep-dives/public-exposure-tunnel.md) and
[Observability and alerting](../deep-dives/observability-and-alerting.md) for topic/subscription
details. Uptime Kuma on `vps0` is the external watchdog via `ntfy.sh`; logtfy and
Renovate also post notifications.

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

**Falco** (modern eBPF in `platform`) watches syscalls, writes JSON events to
Loki, and exposes metrics; custom rules live in
`targets/srv0/k3s-base/files/falco/custom-rules.yaml` and exceptions follow the
`falco-exception-triage` skill. **OpenCanary** is a hostPort honeypot in
`apps-privileged` (`21/3306/5000/8082/9418`) with restricted egress that posts
to an external `ntfy.sh` topic; it is outside the Authelia/CrowdSec edge. See
[Observability and alerting](../deep-dives/observability-and-alerting.md#7-detection).

If Grafana or ntfy is down, Uptime Kuma is the out-of-band alert. If Prometheus
is down, rules emit `DatasourceError` through Grafana. A stuck Grafana alert
scheduler with a healthy HTTP endpoint remains an accepted gap.

## Scripts

| Script | Where | Purpose |
|---|---|---|
| `prereqs.sh` | any machine | Verify prerequisites, install Helm, machine-fact `.env`, state dirs, `infra-compose.service` |
| `init-config.sh` | any machine | Copy config templates; `--detect` sets srv0 `MY_UID` |
| `validate.sh` | any machine | Deploy preflight: config, Helm render, image and security policy |
| `kubeconfig-unlock.sh` | srv0 | Temporary dev kubeconfig; root-only admin config stays 0600 |
| `k3s-server.sh` / `k3s-join.sh` | node | Provision/replace K3s nodes |
| `k3s-node-prep.sh` | node | Sysctls/firewall; called by the K3s scripts |
| `kata-runtime.sh` | srv0 | Install/uninstall the pinned Kata microVM runtime |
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
