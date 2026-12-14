# Operations

Day-to-day tasks: first boot, deploy, verify, update, back up, and maintain.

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
[Security review](security-review.md#owner-accepted-risks-do-not-re-flag-without-a-trigger)).
`srv0-base` and `srv0-apps` build their chart dependencies into the gitignored
`charts/` directory; `validate.sh` does this, and `--dependency-update` covers
direct runs. `k3s-edge` has no dependencies but needs the `edge` namespace from
`srv0-base`.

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
`bash scripts/apply-traefik-crds.sh` before a Traefik chart bump (it renders the
same pinned version and applies only its CRDs server-side). The edge routing
objects live in the separate `srv0-edge` release.

Existing-node cutover (maintenance window):

```bash
# Back up the old routes/releases; keep the old edge-tls Secret until stable.
kubectl get ingressroute,middleware,tlsoption,tlsstore,traefikservice -A -o yaml \
  > /tmp/traefik-crs-before-edge.yaml
helm get values -n kube-system traefik > /tmp/traefik-values-before-edge.yaml
kubectl get secret -n base edge-tls -o yaml > /tmp/edge-tls-before-edge.yaml

# Disable the k3s addon and restart. Check the config first: if a disable: key
# already exists, merge `traefik` into it instead of appending a duplicate key.
sudo grep -n '^disable' /etc/rancher/k3s/config.yaml || true
sudo sh -c 'grep -q "^disable:" /etc/rancher/k3s/config.yaml || printf "\ndisable: [traefik]\n" >> /etc/rancher/k3s/config.yaml'
sudo systemctl restart k3s

# Pre-create edge, apply the pinned upstream CRDs before the base chart applies
# its HelmChart CR, and keep the existing certificate for the cutover.
kubectl create namespace edge --dry-run=client -o yaml | kubectl apply -f -
bash scripts/apply-traefik-crds.sh
crd_wait=0
until kubectl get crd ingressroutes.traefik.io >/dev/null 2>&1 && \
      kubectl get crd middlewares.traefik.io >/dev/null 2>&1; do
  crd_wait=$((crd_wait + 1))
  [ "$crd_wait" -lt 60 ] || { echo "CRDs did not become ready" >&2; exit 1; }
  sleep 2
done
kubectl get secret -n base edge-tls -o json |
  jq 'del(.metadata.resourceVersion,.metadata.uid,.metadata.creationTimestamp,
          .metadata.managedFields,.metadata.selfLink) |
      .metadata.namespace = "edge"' |
  kubectl apply -f -

# Run the SUC controller block from the deploy section first, then adopt the
# pre-created edge namespace into the base release.
helm upgrade --install srv0-base targets/srv0/k3s-base -n base --create-namespace \
  -f targets/srv0/k3s-base/values.yaml -f config/srv0/values.yaml \
  --dependency-update --take-ownership --timeout 15m
helm upgrade --install srv0-apps targets/srv0/k3s-apps -n apps --create-namespace \
  -f targets/srv0/k3s-apps/values.yaml -f config/srv0/values.yaml \
  --dependency-update --timeout 15m
helm upgrade --install srv0-edge targets/srv0/k3s-edge -n edge \
  -f targets/srv0/k3s-edge/values.yaml -f config/srv0/values.yaml \
  --timeout 10m

# Verify; then remove the old base Secret.
kubectl get ds,role,rolebinding -n edge
kubectl rollout status ds/traefik -n edge --timeout=300s
kubectl rollout restart ds/crowdsec-agent -n base
kubectl rollout status ds/crowdsec-agent -n base --timeout=120s
kubectl delete secret -n base edge-tls
```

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

Check the alerting path after a base deploy. Grafana is the evaluator; Prometheus
is only the datasource:

```bash
kubectl -n base exec deploy/prometheus -c prometheus-server -- \
  promtool check config /etc/config/prometheus.yml
kubectl -n base logs deploy/grafana --since=5m | grep -iE 'provisioning|alerting|error'
kubectl -n base port-forward svc/grafana 3000:80
```

In another shell, list rule health and state (`GRAFANA_ADMIN_PASSWORD` is in
`config/srv0/values.yaml`):

```bash
pass=$(yq -r '.GRAFANA_ADMIN_PASSWORD' config/srv0/values.yaml)
curl -s -u "admin:$pass" \
  http://localhost:3000/api/prometheus/grafana/api/v1/rules | jq .
curl -s -u "admin:$pass" \
  http://localhost:3000/api/alertmanager/grafana/api/v2/alerts | jq .
```

Use Grafana → Alerting → Contact points → `ntfy` → **Test** to verify delivery.
Scaling a low-impact app to 0 and waiting out its pending period is the end-to-end
rule test.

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
  The app-to-listener assignment and its exceptions are in the proxy values; a
  client that ignores proxy env stays direct.

```bash
bash scripts/egress-report.sh 24h
```

The report maps Squid client IPs to app pods and prints `pod, domain, count`.
Add a missing strict-app domain to the matching ACL in
`targets/srv0/k3s-base/templates/egress-proxy.yaml`, deploy `srv0-base`, and
retest. The `egress-proxy-broad-env` ConfigMap points at `:3129`; native apps use
`infra.proxyEnvFromBroad`, chart apps use `infra.proxyEnvBroad`.

An app that ignores `HTTP_PROXY` in its own client needs the proxy settings in its
config; OIDC apps can also need a seed hook. `NO_PROXY` lists the public-exposure hub
and `BIGPC_HOST` explicitly because Node's EnvHttpProxyAgent does not treat CIDR
entries as host bypasses; restart native `envFrom` pods after changing the list.
HostNetwork apps and the honeypot stay direct. DNS filtering is not part of this
proxy.

## Updates

Renovate runs as the six-hourly `renovate-daily` CronJob in `base`. App repos extend
`renovate-preset.json`; non-major app updates auto-merge after the `test` check, while
majors wait on the Dependency Dashboard. Infra PRs are never auto-merged; review,
validate, merge, then deploy.

- On-demand Infra run: `bash scripts/renovate.sh infra` (uses the token in
  `config/srv0/values.yaml`).
- Image refs use immutable tags and digests. Channel-only packages are listed in
  `scripts/check-images.sh`; every ref must still carry a digest. Never hand-pin an
  app digest.
- After a Compose deploy that replaced an image, prune old images:
  `sudo docker image prune -af --filter until=336h`. The vps0
  `docker-image-prune.timer` does this monthly; Kubernetes uses kubelet GC.
- Tooling pins such as `HELM_VERSION` in `scripts/prereqs.sh` apply on the next
  `bash scripts/prereqs.sh` run on each machine; it upgrades an existing helm
  when the version differs. No cluster rollout applies them.
- K3s upgrades are handled by the `server-plan`/`agent-plan` in
  `targets/srv0/k3s-base/templates/system-upgrade.yaml`; the controller itself is
  installed from the pinned official Rancher release with the raw `kubectl apply`
  commands in the deploy section. Treat either version bump as a maintenance-window
  change and verify the HelmChartConfig customizations afterward.

See the `renovate-pr-ops` skill for the full PR/deploy workflow.

## Backups

The backup agent runs the scheduled task and keeps the newest two snapshots under
`state_backups/snapshots/<UTC timestamp>/` (`latest` points at the newest). Snapshots
contain `app-data`, `db-dumps`, `compose`, and a manifest. The `auto-backup`/
`backup.infra/exclude` label mechanics are in
[Platform: storage](platform.md#storage).

```bash
bash scripts/state-restore.sh list
bash scripts/state-restore.sh restore [snapshot] [--live]
bash scripts/state-restore.sh db <ns/pvc> [snapshot]
bash scripts/state-restore.sh compose srv0|vps0 [snapshot] [--live]
```

`restore` and `compose` stage by default; `--live` replaces data and may require root.
`restore --live` expects the apps stopped. `compose vps0` uses `VPS0_HOST` (defaults to
`PUBLIC_EXPOSURE_HOST` from `config/srv0/compose.env`) and `SSH_KEY_FILE`
(defaults to `~/.ssh/id_ed25519`); override them explicitly when needed. Syncthing
replicates selected data between `srv0`, `pc`, `bigpc`, and `deck`.

For a Postgres restore drill, stage the snapshot and restore the dump into a scratch
database, not the live one. Use `pg_restore --clean --if-exists` with the owning app
stopped, then verify app startup, login, a write, and sequence health. A stale
sequence shows up as duplicate-key errors (for example when creating a Nextcloud app
password or notification).

## Maintenance

- **Node IP change**: `sudo bash scripts/update-node-ip.sh [--ip X] [--force]`.
  It updates the K3s node-ip config, etcd member peer URLs, flannel annotation, and
  waits for the cluster.
- **LUKS preboot**: `bash scripts/preboot.sh public-exposure|crypt-ssh` installs the
  initramfs unlock module. `public-exposure` uses the `pre0` tunnel key; `crypt-ssh`
  opens dropbear on the LAN.
- **Public-exposure keys**: `bash scripts/public-exposure-keygen.sh [--force]` on
  srv0. `--force` invalidates every client profile.
- **Remote-access clients**: `bash scripts/remote-access-client.sh <client>` on an
  unlocked host.
- **vps0 Authelia**: edit `config/vps0/authelia/` then run
  `bash scripts/render-vps0-authelia.sh` before deploying.
- **API audit log**: `sudo tail -f /var/lib/rancher/k3s/server/logs/audit.log`
  on srv0. It rotates locally (7 days / 7 files / 100 MiB) and is not shipped to
  Loki. Use it for exec/attach/portforward and RBAC-change forensics; Secret
  bodies are never recorded.
- **Secrets encryption**: `sudo k3s secrets-encrypt status` must report
  `Encryption Status: Enabled`. After enabling it on an existing cluster, run
  `sudo k3s secrets-encrypt reencrypt -f` once to rewrite existing Secrets. Back
  up `/var/lib/rancher/k3s/server/cred/encryption-config.json` with the server
  data dir; do not delete the key or the etcd snapshots cannot be restored.
- **Apply K3s hardening to an existing node**: `sudo bash
  scripts/apply-k3s-hardening.sh --reencrypt`. It backs up
  `/etc/rancher/k3s/config.yaml`, installs the audit policy, appends the missing
  audit/encryption keys, restarts K3s, and prints the audit log and
  `secrets-encrypt status`. Control-plane restart; run in a maintenance window.
- **NFS changes**: static PVs are immutable. Changing a `share` requires stopping the
  consuming app, deleting/recreating the PV/PVC, and re-deploying; data lives on the
  host paths. Test subdirectory mounts from the CSI node pod before switching. If the
  NFS server pod itself moves or restarts, restart the NFS client workloads (or reboot
  the node): existing hard mounts keep retrying the old endpoint even though the
  ClusterIP is stable.
- **Certificates**: `edge-tls` is re-issued on the next `srv0-edge` deploy after
  `EDGE_ROUTES` changes. The CrowdSec cert-roll CronJob handles its own leaf/CA
  rotation; its Role is intentionally limited to the five cert Secrets and four
  CrowdSec workloads.
- **Alerting**: edit `targets/srv0/k3s-base/files/alerting/grafana-rules.yaml`
  (rules) or `grafana-policies.yaml` (notification policy), deploy `srv0-base`,
  then run the Grafana checks above. The contact point and ntfy token live in the
  `grafana-alerting-contactpoints` Secret created by `monitoring.yaml`. Do not
  edit provisioned rules in the Grafana UI; they are overwritten on the next
  rollout. Rules share a Reduce + Threshold pipeline, so each series becomes its
  own alert instance with labels preserved. Comparisons need PromQL `bool` so a
  zero-valued failure still crosses the threshold. Fresh installs get all rules
  automatically. File provisioning does not prune removed rules, so an existing
  Grafana DB (or a restored backup) with old rule UIDs needs a one-time deletion
  of the obsolete rules; a new PVC does not.
- **Docker cleanup**: keep `targets/vps0/docker-prune` installed on vps0; pinned
  digests leave old images behind.

## Scripts

| Script | Where | Purpose |
|---|---|---|
| `prereqs.sh` | any machine | Packages, Helm, Docker, machine-fact `.env`, state dirs |
| `init-config.sh` | any machine | Copy config templates; `--detect` sets srv0 `MY_UID` |
| `validate.sh` | any machine | Deploy preflight: config, Helm render, image and security policy |
| `kubeconfig-unlock.sh` | srv0 | Temporary dev kubeconfig; root-only admin config stays 0600 |
| `k3s-server.sh` / `k3s-join.sh` | node | Provision/replace K3s nodes |
| `k3s-node-prep.sh` | node | Sysctls/firewall; called by the K3s scripts |
| `apply-k3s-hardening.sh` | srv0 (root) | Backfill audit/encryption config on an existing server |
| `egress-report.sh` | any machine with kubectl | Squid client-IP → pod → domain report |
| `update-node-ip.sh` | srv0 | Node-IP/etcd/flannel update |
| `preboot.sh` | srv0 | Initramfs LUKS unlock |
| `public-exposure-keygen.sh` | srv0 | Tunnel keys + confs |
| `remote-access-client.sh` | unlocked host | Fetch an AmneziaWG client profile |
| `renovate.sh` | any machine | On-demand Renovate run |
| `repos.sh` | any machine | Repo list from `config/srv0/values.yaml` |
| `state-restore.sh` | srv0 | List/stage/restore backups |
| `check-images.sh` | any machine | Image pinning policy |
