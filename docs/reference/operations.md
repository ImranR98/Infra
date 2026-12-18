# Operations

Back to [docs index](../README.md).

Day-to-day tasks: first boot, deploy, verify, update, back up, and maintain.
Configuration and secret layout live in
[Deploy and config flow](../deep-dives/deploy-and-config-flow.md#2-configuration-and-secrets-model).

## First boot

Host provisioning is Ansible. From the repo root:

```bash
# shellcheck disable=SC1091
source versions.env
ansible-galaxy collection install -r ansible/requirements.yml
(cd ansible && ansible-playbook playbooks/site.yml --check --diff)
(cd ansible && ansible-playbook playbooks/site.yml)
```

The default inventory lives in `ansible/inventory/hosts.ini` and requires only
the logical `srv0` and `vps0` hosts, contacted over SSH aliases. Put real
addresses, SSH users, optional `bigpc`/`rpi`, or non-default checkout paths in a
gitignored `ansible/inventory/hosts.local.ini` and pass it alongside the default
inventory, or define SSH aliases in `~/.ssh/config`. `pc` and `deck` have no SSH
server; run `playbooks/site.yml` on those hosts using
`-i inventory/local-pc.ini` or `-i inventory/local-deck.ini`. To run locally on
srv0 instead of over SSH, use `-i inventory/local-srv0.ini`. Example:

```bash
cd ansible
# from pc or another controller, targeting srv0/vps0 (SSH aliases or local overrides)
ansible-playbook playbooks/site.yml --limit srv0 --ask-become-pass
ansible-playbook -i inventory/hosts.ini -i inventory/hosts.local.ini \
  playbooks/site.yml --limit vps0 --ask-become-pass
# locally on srv0 / pc / deck
ansible-playbook -i inventory/local-srv0.ini playbooks/site.yml --limit srv0 --ask-become-pass
ansible-playbook -i inventory/local-pc.ini playbooks/site.yml --limit pc --ask-become-pass
ansible-playbook -i inventory/local-deck.ini playbooks/site.yml --limit deck --ask-become-pass
```

Fill `config/<target>/` from its
template with `scripts/init-config.sh` (see
[Deploy and config flow](../deep-dives/deploy-and-config-flow.md#2-configuration-and-secrets-model)),
then validate:

```bash
bash scripts/validate.sh srv0
bash scripts/validate.sh vps0
```

Ansible is idempotent. It never deletes `~/infra_state/`, never changes the
root-only K3s kubeconfig mode, and does not print secret values. Install the
pinned deploy/validation tools from `versions.env` (Helm, Helmfile, helm-diff,
helm-unittest, Kyverno CLI, kubeconform) on the machine that runs `deploy.sh`.

## Deploy

### srv0 — K3s

The admin kubeconfig is root-only. Open a session in one terminal:

```bash
bash scripts/kubeconfig-unlock.sh
```

In another terminal, from a clean committed checkout:

```bash
bash scripts/deploy.sh diff     # validate + show Helmfile diff
bash scripts/deploy.sh apply    # Helmfile apply + verify-srv0 health gate
```

`deploy.sh` requires a clean tree, validates the repo, records the Git revision
in `srv0-deploy-info`, applies `helmfile.yaml.gotmpl` in dependency order, and
waits for workloads and K3s HelmChart Jobs. `helmfile.yaml.gotmpl` owns
`srv0-base`, `srv0-kyverno`, `srv0-backup`, `srv0-apps`, `srv0-edge` and
`srv0-deploy-meta`. See `docs/decisions/0001-local-push-deployment.md`.

One-time bootstrap before the first Helmfile deploy (or when SUC changes):

```bash
# Official SUC controller (base chart owns the Plans).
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
bash scripts/apply-traefik-crds.sh
```

The first base upgrade after a kubectl-applied state still needs
`--take-ownership`; normal Helmfile upgrades do not.

Kata microVM runtime remains an operational helper because the upstream
kata-deploy chart is adapted for srv0's SELinux context:

```bash
bash scripts/kata-runtime.sh install srv0
kubectl get runtimeclass kata-qemu-runtime-rs
kubectl get node srv0 -L katacontainers.io/kata-runtime
```

Ansible invokes the same helper during provisioning. After a merged
`KATA_VERSION` PR, run `install` on every Kata-labelled node and restart the
microVM workloads. `uninstall` removes the runtime, restarts K3s, and removes
the node label. The `srv0-base` chart owns the RuntimeClass and `srv0-apps`
opts the selected microVM workload pods in.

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

Ansible can converge the stacks from the local checkout:

```bash
(cd ansible && ansible-playbook playbooks/compose.yml -e compose_deploy=true)
```

Or run from the repo root, on the target, with sudo:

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
- Tool pins live in `versions.env` and are used by CI and local deployment
  tooling; install matching versions on the host before deploying. Helm chart
  versions are pinned in `targets/srv0/k3s-*/Chart.yaml` / `Chart.lock`.
- K3s upgrades are handled by the `server-plan`/`agent-plan` in
  `targets/srv0/k3s-base/templates/system-upgrade.yaml`; the controller itself is
  installed from the pinned official Rancher release. Treat either version bump
  as a maintenance-window change and verify the Plans/HelmChart CR values
  afterward (the repo has no `HelmChartConfig` resources).

See the `renovate-pr-ops` skill for the full PR/deploy workflow.

## Backups

Backups use Velero + RustFS (`targets/srv0/k3s-backup`). The stack stays disabled
until the optional `backup:` block is filled in `config/srv0/values.yaml`; the
commented example is in `targets/srv0/config_template/values.yaml`. Velero
schedules select PVCs by label (`auto-backup=true`), and every PVC carries an
explicit true/false decision. There is no user-managed backup repository
password: Velero uses its built-in Kopia credential, and Compose restic uses
`--insecure-no-password`; RustFS S3 credentials remain storage API auth. See
`docs/decisions/0004-velero-rustfs-backups.md` and
[Storage and backups](../deep-dives/storage-and-backups.md).

```bash
# Status and schedules
kubectl -n backup get backupstoragelocation,schedule,backup
kubectl -n backup get podvolumebackup

# On-demand backup and restore into scratch
velero backup create manual-check --from-schedule daily-state --wait
velero backup describe manual-check --details
velero restore create --from-backup manual-check --include-namespaces apps
```

Postgres pods run a Velero pre-backup hook that writes a logical dump into the
database volume before the file-system copy. Do restore drills into scratch
databases/namespaces, never directly over live data. Restoring after a cluster
loss is GitOps-first (Ansible + Helmfile recreate the cluster) followed by
Velero volume-data restore. Compose state is backed up by the
`compose-backup-*` CronJobs to per-target paths in RustFS and restored with
`restic --insecure-no-password`; RustFS data replication off srv0 is handled
externally.

## Maintenance

- **Node IP change**: `sudo bash scripts/update-node-ip.sh [--ip X] [--force]`.
  It updates the K3s node-ip config, etcd member peer URLs, flannel annotation, and
  waits for the cluster. Normal provisioning and node configuration come from
  Ansible (`ansible/playbooks/site.yml`).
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
- **Docker cleanup**: the Ansible `vps0_hardening` role installs the monthly
  `docker-image-prune.timer` on vps0; pinned digests leave old images behind.
- **vps0 external watchdog**: Prometheus + blackbox-exporter + Alertmanager run
  in the vps0 Compose stack and post to `ntfy.sh/${NTFY_FALLBACK_PREFIX}external_watchdog`.
  Uptime Kuma and its state dir were retired.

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
details. Prometheus + blackbox-exporter + Alertmanager on `vps0` are the
external watchdog via `ntfy.sh`; logtfy and Renovate also post notifications.

### Dashboards and operational UIs

| UI | Host | Notes |
|---|---|---|
| Grafana | `grafana.<SERVICES_DOMAIN>` | Authelia OIDC; dashboards and alerting |
| Headlamp | `k8s.<SERVICES_DOMAIN>` | Read-only Kubernetes UI via a scoped ClusterRole |
| Dozzle | `docker.<CLOUD_SERVICES_DOMAIN>` | vps0 container logs; read-only Docker socket proxy |
| Uptime | — | Replaced by Prometheus/blackbox/Alertmanager on vps0 (no public UI) |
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

If Grafana or ntfy is down, `vps0`'s Prometheus/blackbox/Alertmanager watchdog
is the out-of-band alert. If Prometheus is down, rules emit `DatasourceError`
through Grafana. A stuck Grafana alert scheduler with a healthy HTTP endpoint
remains an accepted gap.

## Scripts

| Script | Where | Purpose |
|---|---|---|
| `deploy.sh` | srv0 | Validate, Helmfile diff/apply, health gate, record Git SHA |
| `verify-srv0.sh` | srv0 | Wait for workloads and report failed HelmChart Jobs |
| `init-config.sh` | any machine | Copy config templates; `--detect` sets srv0 `MY_UID` |
| `validate.sh` | any machine | Deploy preflight: config, Helm schema/tests, Kyverno CLI, image policy |
| `kubeconfig-unlock.sh` | srv0 | Temporary dev kubeconfig; root-only admin config stays 0600 |
| `kata-runtime.sh` | srv0 | Operational Kata runtime install helper (also invoked by Ansible) |
| `egress-report.sh` | any machine with kubectl | Squid client-IP → pod → domain report |
| `update-node-ip.sh` | srv0 | Rare node-IP/etcd/flannel maintenance |
| `preboot.sh` | srv0 | Initramfs LUKS unlock |
| `public-exposure-keygen.sh` | srv0 | Tunnel keys + confs |
| `remote-access-client.sh` | unlocked host | Fetch an AmneziaWG client profile |
| `renovate.sh` | any machine | On-demand Renovate run |
| `repos.sh` | any machine | Repo list from `config/srv0/values.yaml` |
| `check-images.sh` | any machine | Image pinning policy |
| `apply-traefik-crds.sh` | any machine with Helm | Re-render and apply pinned Traefik CRDs |
| `render-vps0-authelia.sh` | any machine | Render vps0 Authelia config from `config/` |

Host provisioning and Compose convergence live under `ansible/`; see
`ansible/playbooks/site.yml` and `ansible/playbooks/compose.yml`.
