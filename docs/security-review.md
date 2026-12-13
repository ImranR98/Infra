# Security review notes

Review date: 2026-12-12. Scope: live `srv0` K3s, live `vps0` Compose edge, the
public/private HTTP edge, Authelia, CrowdSec, RBAC, NetworkPolicies, storage,
host hardening, and the repository's security-relevant code.

This page records **owner-accepted risks**, **reviewed limitations**, and the
evidence behind them. A later review should start from these assumptions. Do not
re-open an item as a new finding unless its **re-review trigger** has changed or
new evidence appears.

## Owner-accepted risks (do not re-flag without a trigger)

| ID | Accepted risk | Why / current state | Trigger to re-open |
|---|---|---|---|
| AR-1 | Syncthing syncs `Main/Infra` including `config/` and `state_backups/` to trusted remote devices | Owner decision; remote devices are trusted and the folder is `sendreceive`. `.stignore` still only excludes restic locks/cookies. | A new or untrusted Syncthing device is added, a device is lost/compromised, or backups move off encrypted storage. |
| AR-2 | Public `ImranR98/Infra` git history contains old service credentials | Owner decision. The current Nextcloud/Authelia admin hashes were checked and do **not** match the historical values. The leaked base string still appears in a Jellyfin OpenSubtitles plugin credential in `state_backups` (third-party, low value); it is not used for cluster/edge access. | The repo visibility changes, a historical password is used for cluster/edge access, or the third-party account is reused elsewhere. |
| AR-3 | The home WAN IP is not in either CrowdSec allowlist | Owner decision. A `/.env`-style probe from home can self-ban the public edge (28-day default). The 2026-12-12 review removed the bans it triggered. | Repeated self-bans, or the WAN IP becomes static enough to allowlist safely. |
| AR-4 | vps0 Authelia `users_database.yml` has password-like comments; `db.sqlite3` is mode `0644` | Owner decision. The file lives under `/root`; the comments do not match current hashes; the DB is covered by the host/root boundary. | vps0 state moves outside `/root` or the DB is exposed to another UID/container. |
| AR-5 | Authelia password policy is disabled on both edges | Owner decision. Admin accounts use 2FA; login is rate-limited/regulated; users are trusted. | A non-admin account gets access to sensitive apps, or a weak-password incident occurs. |
| AR-7 | Alloy instance roles and the Alloy operator still have some secret/configmap reach | The `Alloy` CR now carries discovery-only rules without `secrets`; the live instance ClusterRoles were patched. The operator is scoped to `base` with `createClusterRoles: false`, but its `alloy-objects` Role and the Alloy chart defaults may re-add rules on reconcile/upgrade. | An Alloy/operator upgrade, a new collector, or a changed `Alloy` CR. Verify the generated roles after each change. |
| AR-8 | NFS `no_root_squash` on `/exports/apps`; exports use `*` | Intentional. `nfs-apps` sets `mountPermissions: "0777"` (CSI node root chmod) and root init/entrypoint chowns exist (linkwarden/nextcloud/authelia postgres, plik, syncthing, d4ta-flow, and several app entrypoints). Narrowing the export client to `LAN_CIDR` during this review broke new mounts with `mount.nfs: Operation not permitted`; `*` was restored. | A tested NFS migration removes root chowns/`mountPermissions`, or the NFS client model changes. Do not flip `root_squash` without the canary documented in `docs/platform.md#storage`. |
| AR-9 | Home Assistant mounts the host `/run/dbus/system_bus_socket` (Bluetooth) | Intentional: HA uses BlueZ and direct HCI sockets; HA is LAN/VPN-only behind `private-access` and its own auth. Only `trusted_proxies` was narrowed in this review. | A filtered D-Bus proxy/private BlueZ sidecar is introduced, or HA becomes remotely reachable. |
| AR-11 | `helm-hooks` SA can `pods/exec` any pod in `apps` | Deploy-only seed hooks need `kubectl exec` into the target app; RBAC cannot restrict `pods/exec` by pod label. `secrets create` is limited to `immich-seed-admin`; hook images are digest-pinned and hooks are short-lived. | A non-deploy workload gets this SA, or the hook scripts/images are changed. |
| AR-12 | `filebrowser` and `d4ta-flow` have broad `Main`/`infra_state` mounts | Intentional: file manager and backup orchestrator. Filebrowser is OIDC admin-only and excludes `Infra/state_backups`/`Infra/config` from indexing; d4ta-flow is behind Authelia and is the backup tool. | Either app becomes unauthenticated, or a non-admin path can reach the mounts. |
| AR-13 | vps0 `dockerproxy-traefik` still permits `containers/{id}/json` | Required by the Traefik Docker provider. The socket was split: Dozzle has logs/stats only and logtfy has its own inspect/log proxy; neither shares Traefik's proxy. | A Traefik plugin/provider change removes inspect, or Dozzle/logtfy no longer need their proxies. |
| AR-14 | Public apps without Authelia (`immich`, `nextcloud`, `jellyfin`, `navidrome`, `linkwarden`, `seerr`, `plik`, `ntfy`, `open-webui`, `fmd`, `opodsync`) use their own auth | Intentional so native clients and OIDC flows work. Registration is disabled/gated where applicable (`opodsync /register.php` is now behind Authelia; `plik` is forced auth; `ntfy` denies anonymous). | An app enables open signup, loses its own auth, or gets a public admin/default account. |
| AR-15 | `vps0` SSH permits root key-only login; `ubuntu` has no NOPASSWD grant now | Key-only root is the deploy path; password auth and X11 are off, allow-agent-forwarding is on, TCP forwarding is off, fail2ban is active. | The key set changes or an alternate auth method is enabled. |
| AR-16 | Traefik can read Secrets in `edge` | The CRD and Ingress providers always start Secret informers for watched namespaces. Traefik now watches only `edge`; the Secrets there are `edge-tls`, cert-manager temporary certificate material, and the Traefik Helm release metadata (chart values only, no app secrets). `validate.sh` rejects rendered application Secrets in `edge`; app/base/kube-system Secrets are out of scope of the namespaced Role. | Any application Secret or non-cert workload is added to `edge`, the Role is widened, or a provider namespace is changed. |

## Resolved after the 2026-12-12 review

- **AR-10 — K3s audit/encryption and PSA:** resolved. API audit logging writes to
  `/var/lib/rancher/k3s/server/logs/audit.log` (7 days / 7 files / 100 MiB;
  metadata only for Secrets/ConfigMaps, request+response for exec/attach/
  portforward). etcd secrets encryption is enabled and existing Secrets were
  reencrypted. PSA is split: `platform` and `apps-privileged` are the named
  privileged exceptions, while `base` and `apps` enforce `baseline`.
  Re-review trigger: an audit-* flag is removed, encryption is disabled, or a
  privileged workload is moved back into `base`/`apps`.
- **AR-6 — Traefik cluster-wide Secret read:** resolved. The k3s Traefik addon is
  disabled; `srv0-base` owns the pinned `traefik` chart HelmChart CR in `edge`,
  and the upstream chart's `crds/` plus `scripts/apply-traefik-crds.sh` own the
  CRDs. Traefik has one
  namespaced Role/RoleBinding, no ClusterRole, and its
  CRD/Ingress providers watch only `edge` with ExternalName backends. The only
  Secrets it can read are the edge certificate material and the Traefik Helm
  release metadata (AR-16).
  Re-review trigger: a Traefik ClusterRole is added, a provider namespace is
  widened, or Gateway API is re-enabled on srv0.

## Reviewed and verified (not findings)

These were tested during the 2026-12-12 review and should not be re-flagged as
new findings without new evidence:

- Authelia forward-auth did not accept forged `X-Forwarded-Host`,
  `X-Forwarded-Uri`, or `X-Original-URL` on either edge (tested; redirect to auth).
- NetworkPolicies are enforced: app→NFS/Authelia/other-namespace destinations were
  blocked; API-server and declared paths were reachable.
- Kubernetes API and kubelet returned 401 anonymously; etcd did not answer without
  mTLS. No NodePort/LoadBalancer services.
- No Critical/Emergency Falco alerts in the review window; CrowdSec LAPI/bouncer,
  appsec, geoblock, and fail2ban were active.
- Current Secrets did not contain short/common password values; current Nextcloud,
  Grafana, Plik, and Authelia admin values did not match the leaked candidates.
- OIDC clients use exact redirect URIs and secret-file references; most are
  `two_factor`; Linkwarden is intentionally `one_factor` with registration disabled.
- Edge TLS is one exact-SAN certificate on both secure listeners; private routes
  are websecure-only and carry `private-access`.
- `srv0` root is LUKS; SELinux and firewalld are active. `vps0` UFW defaults deny;
  Docker containers are unprivileged; Dozzle actions are disabled.

## Operational findings from this review (context, not open security work)

- **Traefik routing/RBAC (historical):** the old Gateway provider required
  base/apps watches, and the earlier custom-RBAC test failed because the Ingress/CRD
  providers were left unscoped. The final design disables Gateway, self-manages
  Traefik in `edge`, watches only `edge`, and uses ExternalName aliases. The old
  addon and its CRD release are disabled; the upstream chart's `crds/` installs
  the CRDs and `scripts/apply-traefik-crds.sh` applies chart-bump updates with
  server-side apply.
- **NFS mount test:** narrowing the export client to `LAN_CIDR` made new CSI mounts
  fail with `mount.nfs: Operation not permitted`; the wildcard was restored. A manual
  NFSv4.2 mount from the CSI node succeeded once the server was ready. `showmount`
  times out because `rpc.mountd` uses an unexposed high port; NFSv4.2 does not need it.
- **Syncthing readiness:** the GUI binds pod loopback with TLS; a kubelet probe with
  `host: 127.0.0.1` runs on the node and cannot reach it. The readiness probe now
  checks the pod's sync listener on 22000.
- **Jellyfin 500 (historical):** the Gateway namespace-scope failure was fixed
  before the edge migration; the current Jellyfin route is generated from
  `EDGE_ROUTES.tv` and `/web/` is the smoke check.
- **Syncthing hostNetwork:** removed so its source is the pod network and it is not
  implicitly trusted by the NFS node-IP export. It keeps LAN sync with hostPorts
  22000/21027 and a LAN-only NetworkPolicy.

## Open hardening (accepted scope, not regressions)

- Home Assistant filtered D-Bus proxy / private BlueZ (AR-9). The installer and
  unit are in `scripts/install-ha-dbus-proxy.sh` /
  `scripts/xdg-dbus-proxy-ha.service`; HA still mounts the host bus until the
  host service is installed and the chart is switched.
- NFS `root_squash` migration canary (AR-8). Exports are narrowed (LAN + pod
  CIDR), the avoidable root chowns are gone, the NFS PVs were rebuilt without
  `mountPermissions`, `fsGroup` was removed from the NFS pods, Immich
  PostgreSQL runs as UID 999, and D4TA's HOME moved to local-apps. Root squash
  is still off because Nextcloud, Meilisearch, FreshRSS, and remote-access still
  write/chown NFS data as root. Finish those app UID/ownership changes, then
  flip `/exports/apps` with a canary.
- Re-check generated Alloy instance/operator roles after upgrades (AR-7).
- Keep the self-managed Traefik edge: no ClusterRole, providers scoped to `edge`,
  upstream CRDs applied via `scripts/apply-traefik-crds.sh`, and no application
  Secret in `edge`. Re-check the rendered Role/provider args after Traefik chart upgrades
  (AR-16).
- Rotate the `state_backups`/`config` path or `.stignore` if the Syncthing trust
  model changes (AR-1).

## Re-review commands

```bash
# Auth bypass smoke tests
curl --noproxy '*' -sk -o /dev/null -w '%{http_code} %{redirect_url}\n' \
  -H 'X-Forwarded-Host: auth.home.imranr.dev' https://grafana.home.imranr.dev/
curl --noproxy '*' -sk -o /dev/null -w '%{http_code} %{redirect_url}\n' \
  -H 'X-Forwarded-Host: auth.cloud.imranr.dev' https://docker.cloud.imranr.dev/

# RBAC checks
kubectl auth can-i --list --as=system:serviceaccount:edge:traefik
kubectl auth can-i get secrets -n base --as=system:serviceaccount:edge:traefik
kubectl auth can-i get secrets -n apps --as=system:serviceaccount:edge:traefik
kubectl auth can-i get secrets -n kube-system --as=system:serviceaccount:edge:traefik
kubectl auth can-i get secrets -n edge --as=system:serviceaccount:edge:traefik
kubectl auth can-i --list --as=system:serviceaccount:base:loki
kubectl auth can-i --list --as=system:serviceaccount:base:k8s-monitoring-alloy-logs

# Edge / app smoke
curl --noproxy '*' -sk -o /dev/null -w '%{http_code}\n' https://tv.home.imranr.dev/web/
curl --noproxy '*' -sk -o /dev/null -w '%{http_code}\n' https://opodsync.home.imranr.dev/register.php

# vps0 host
ssh root@vps0.imranr.dev 'sshd -T | grep -E "^(passwordauthentication|permitrootlogin|x11forwarding|allowtcpforwarding|allowagentforwarding) "; fail2ban-client status sshd; docker logs dockerproxy-traefik --tail 5; docker logs dockerproxy-ui --tail 5'
```
