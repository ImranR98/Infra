# Update and maintain

## Updates and Renovate

Renovate runs as the six-hourly `renovate` CronJob in `base`. App repos
auto-merge non-major updates after their required `test` check; majors wait on
the Dependency Dashboard. **Infra PRs are never auto-merged:** review, validate,
merge, then deploy with [Deploy and verify](deploy.md).

- On-demand run: `bash scripts/renovate.sh infra` (uses the token in
  `config/srv0/values.yaml`).
- Image policy is enforced by `bash scripts/check-images.sh`: exact tags carry
  digests; floating/channel tags need a digest; documented exceptions include
  tag-only Frigate/Immich images and the tagless `rancher/k3s-upgrade`. Never
  hand-pin an app digest.
- After a Compose deploy that replaced an image, prune old images:
  `sudo docker image prune -af --filter until=336h` (vps0 also has a monthly
  timer).
- Tool pins such as `HELM_VERSION` in `scripts/prereqs.sh` apply on the next
  `bash scripts/prereqs.sh` run on each machine; no cluster rollout applies them.
- See [decision 0016](../decisions/0016-renovate-and-image-policy.md).

## K3s, Kata, and Traefik maintenance

**K3s upgrades** are owned by the `server-plan`/`agent-plan` in
`targets/srv0/chart/templates/base/cluster/system-upgrade.yaml`. Treat a K3s or
SUC version bump as a maintenance-window change; re-apply the official SUC
manifests when `SUC_VERSION` changes, deploy `srv0`, and verify the Plans and
HelmChart values (the repo has no `HelmChartConfig` resources).

**Kata runtime** is installed by the node setup. To update/reinstall or remove
(with kubectl unlocked):

```bash
bash scripts/kata-runtime.sh install srv0
bash scripts/kata-runtime.sh uninstall srv0
kubectl get runtimeclass kata-qemu-runtime-rs
kubectl get node srv0 -L katacontainers.io/kata-runtime
```

A merged `KATA_VERSION` Renovate PR is inert until `install` runs on every
Kata-labelled node and microVM workloads restart. `uninstall` removes the
runtime, restarts K3s, and removes the node label.

**Traefik chart bumps:** run `bash scripts/apply-traefik-crds.sh` before the
upgrade, then deploy `srv0` and wait for the HelmChart/rollout and certificate.
Do not re-enable the K3s Traefik addon or add a ClusterRole.

## Certificates, keys, and access

- **Certificates:** `edge-tls` reissues on the next `srv0` deploy after
  `edge.routes` changes. CrowdSec cert-roll rotates its leaves automatically;
  its Role is limited to those cert Secrets and CrowdSec workloads.
- **Public-exposure keys:** `bash scripts/public-exposure-keygen.sh` on `srv0`.
  `--force` invalidates every client profile until redeployed; without `--force`
  it fills missing keys and rewrites configs.
- **Remote-access profiles:** `bash scripts/remote-access-client.sh <CLIENT>`
  on an unlocked host writes a profile under gitignored `config/` or `--stdout`.
  It does not validate the file; keep it mode `0600` and check it in your VPN
  client. Remove a client from the server and regenerate to revoke it.
- **Preboot/LUKS:** `bash scripts/preboot.sh public-exposure` installs the
  initramfs WireGuard/dropbear module; `crypt-ssh` opens dropbear on the LAN
  only. Both need the host's gitignored config.
- **vps0 Authelia:** edit `config/vps0/authelia/`, run
  `bash targets/vps0/authelia/render.sh`, then restart
  `infra-compose.service`.
- **Node IP change:** `sudo bash scripts/update-node-ip.sh [--ip <IP>]` updates
  K3s node-ip config, etcd peer URLs, flannel annotation, and waits for the
  cluster.

## Security and monitoring maintenance

- **API audit log:** host-local at
  `/var/lib/rancher/k3s/server/logs/audit.log`, rotated locally, not shipped to
  Loki. Secret bodies are never recorded.
- **Secrets encryption:** `sudo k3s secrets-encrypt status` must show
  `Encryption Status: Enabled`. Back up
  `/var/lib/rancher/k3s/server/cred/encryption-config.json` with the server
  data dir; losing it makes etcd snapshots unreadable.
- **NFS changes:** static PVs are immutable; stale hard mounts may need client
  restarts. Test subdirectory mounts first and follow the checklist in
  [Backup and restore](backup-and-restore.md#after-storage-or-restore-changes).
- **Alerting:** edit `targets/srv0/chart/files/alerting/prometheus-rules.yaml`
  (Prometheus rules) or `loki-rules.yaml` (Loki ruler/Falco), deploy `srv0`,
  and check rule/alert health in Prometheus/Alertmanager. Run
  `bash scripts/apply-observability-crds.sh` before an observability chart bump
  that changes operator CRDs. See [Observability reference](../reference/observability.md).
- **Grafana dashboards:** edit `grafana.dashboardProviders`/`grafana.dashboards`
  in `kube-prometheus-stack.yaml`; the chart-generated init container downloads
  the pinned dotdc and Falco dashboards on Grafana pod start, while the
  repo-owned logs dashboard (`targets/srv0/chart/files/dashboards/kubernetes-logs.json`,
  key `kubernetes-logs`, title `Kubernetes / Logs`) is mounted inline. It
  filters namespace, app/workload and search using the `workload` label added
  by `k8s-monitoring` `extraDiscoveryRules`. Renovate tracks
  `dotdcDashboardsVersion` and the remaining Grafana.com revision URL under
  the existing custom managers. Removing a URL entry can leave its old JSON in
  `/var/lib/grafana/dashboards/{kubernetes,falco}` on the Grafana PVC; clean it
  if needed (the inline logs dashboard shadows the old path). All upstream and
  Loki chart dashboards remain disabled.
- **Falco exceptions:** use the `falco-exception-triage` skill/playbook; keep
  exceptions narrow and path/target-scoped.
- **Docker cleanup:** keep `targets/vps0/docker-prune` installed on vps0;
  pinned digests leave old images behind.

## Script reference

See [Scripts reference](../reference/scripts.md) for every script, where it
runs, and what it does.
