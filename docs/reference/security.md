# Security

Back to [docs index](../README.md).

Two Traefik instances and two security stacks protect the traffic that terminates
on each host. `vps0` owns the public entry point; `srv0` protects its own origin
and the `home.*` tree. Each host stays independently defensible.

## vps0 — public entry point

`targets/vps0/compose/compose.edge.yaml` runs Traefik on `web` (:80) and `websecure`
(:443), with ACME via TLS-ALPN-01 (no HTTP challenge interception, so `srv0`'s
cert-manager HTTP-01 challenges can pass through the tunnel), a Docker provider
behind `dockerproxy-traefik`, no Traefik-level Cloudflare `X-Forwarded-For`
trust (hosts are DNS-only; the CrowdSec plugin has its own trusted-IP list), and
a catch-all HTTP → HTTPS redirect. File middlewares are `authelia`,
`crowdsec-bouncer` (stream mode + AppSec), `geoblock`, and the `home.*` TCP
passthrough to `10.99.0.2:8443` with PROXY protocol. `traefik-logrotate` caps the
access log CrowdSec reads. Full walkthrough:
[Edge routing and authentication](../deep-dives/edge-and-auth.md).

## srv0 — private origin and public tunnel target

`srv0` runs the self-managed Traefik in `edge`; listeners, `edge.routes`, TLS,
and the RBAC/lifecycle model are in
[Edge routing and authentication](../deep-dives/edge-and-auth.md) and
[Platform: edge and routing](platform.md#edge-and-routing). The HTTP-01 solver
Ingress is in `edge`, so cert-manager still works on the namespaced Ingress
provider.

## Authentication and access control

- **Authelia** guards routes that need SSO. On `srv0`, the deployment, Postgres,
  Redis, OIDC clients, and final admin catch-all are in the chart; deployment
  group/user rules come from `authelia.accessControlRules` in
  `config/srv0/values.yaml`. On `vps0`, structural bypasses live in the chart and
  deployment-specific rules live in `config/vps0/authelia/access_control.yml`,
  rendered by `targets/vps0/authelia/render.sh`. Do not add personal group names
  to charts.
- Some routes deliberately have no Authelia forward-auth filter; they rely on
  their own auth. `edge.routes.exposure` and route rules decide which ones stay
  LAN/VPN-only. Do not put Authelia forward-auth in front of an app that already
  authenticates with HTTP Basic Auth over the same `Authorization` header; use
  app-native auth or an app-specific sidecar instead. Apps that use OIDC use
  Authelia as the provider; the app-specific username mapping lives with the
  app's notes. See [Edge routing and authentication](../deep-dives/edge-and-auth.md#7-authentication-in-depth).
- **CrowdSec** runs on `vps0` and `srv0`; the srv0 chart includes LAPI, agent,
  AppSec, and a cert-roll CronJob whose Role can read only the five cert Secrets
  and patch the four CrowdSec workloads. Its CA (`targets/srv0/chart/templates/base/security/crowdsec-pki.yaml`) is a
  long-lived trust anchor so only the 90-day leaves rotate.
- **AppSec and upload endpoints** — AppSec parses JSON bodies into WAF arguments
  and drops bodies over `SecArgumentsLimit` (default 1000) as `too_many_args`.
  `crowdsec-bouncer-no-appsec` keeps LAPI/IP decisions without AppSec and is used
  only for `edge.routes.data`'s `/flow/tasks/api/upload` rule, where D4TA FL0W
  accepts raw multi-MB exports. Add a similar path-scoped rule for another
  body-heavy upload; never a host-wide exclusion.
- **Rate limits** — per-IP limits in `rate-limits.yaml` protect Authelia `/api`
  (20/s, burst 60; `/static` exempt), `ntfy` (20/s, burst 50), and admin
  dashboards (20/s, burst 50), complementing CrowdSec and Authelia regulation.
- **Falco** and **OpenCanary** are separate detection systems, documented in
  [Observability and alerting](../deep-dives/observability-and-alerting.md#7-detection).

## Accepted risks

Review date: 2026-12-21 (vps0 SSH TCP forwarding narrowed to the srv0 jump
target, AR-15; tvtrack microVM on the mapped `tvtrack-data` NFS
export added to AR-14/AR-22; microVM rollout, Immich API split, and scoped NFS
exports documented 2026-12-18, AR-22; Syncthing `hostNetwork` decision reverted
2026-12-13, AR-18; FL0W upload AppSec exception added 2026-12-13). Do not re-open an item as
a new finding unless its re-review trigger has changed or new evidence appears.

| ID | Accepted risk | Why / current state | Trigger to re-open |
|---|---|---|---|
| AR-1 | Syncthing syncs `Main/Infra` including `config/` and `state_backups/` to trusted remote devices | Owner decision; remote devices are trusted and the folder is `sendreceive`. `.stignore` only excludes restic locks, cookies, and sync-conflict files. | A new or untrusted Syncthing device is added, a device is lost/compromised, or backups move off encrypted storage. |
| AR-2 | Public `ImranR98/Infra` git history contains old service credentials | Owner decision. Current Nextcloud/Authelia admin hashes do not match historical values. The leaked base string still appears in a Jellyfin OpenSubtitles plugin credential in `state_backups` (third-party, low value); it is not used for cluster/edge access. | Repo visibility changes, a historical password is used for cluster/edge access, or the third-party account is reused elsewhere. |
| AR-3 | The home WAN IP is not in either CrowdSec allowlist | Owner decision. A `/.env`-style probe from home can self-ban the public edge (28-day default). | Repeated self-bans, or the WAN IP becomes static enough to allowlist safely. |
| AR-4 | vps0 Authelia `users_database.yml` has password-like comments; `db.sqlite3` is mode `0644` | Owner decision. Files live under `/root`; comments do not match current hashes; the DB is covered by the host/root boundary. | vps0 state moves outside `/root` or the DB is exposed to another UID/container. |
| AR-5 | Authelia password policy is disabled on both edges | Owner decision. Admin accounts use 2FA; login is rate-limited/regulated; users are trusted. | A non-admin account gets access to sensitive apps, or a weak-password incident occurs. |
| AR-7 | Alloy configs are generated by the upstream k8s-monitoring chart | The Alloy operator is disabled. The `srv0` chart depends on the upstream `alloy` chart twice with generated ConfigMaps, a shared `srv0-alloy` ServiceAccount, and a discovery-only `srv0-alloy-collector` ClusterRole (no Secrets, no RBAC write). A config change is picked up by the config-reloader sidecar. | A k8s-monitoring upgrade, a new collector, or a changed Alloy config. Verify `kubectl auth can-i get secrets -A` is `no` for `srv0-alloy`. |
| AR-11 | `helm-hooks` SA can `pods/exec` any pod in `apps` | Deploy-only seed hooks need `kubectl exec` into the target app; RBAC cannot restrict `pods/exec` by pod label. `secrets create` is limited to `immich-seed-admin`; hook images are digest-pinned and short-lived. | A non-deploy workload gets this SA, or hook scripts/images change. |
| AR-12 | `filebrowser` and `d4ta-flow` have broad `Main`/`infra_state` mounts | Intentional: file manager and backup orchestrator. Filebrowser is OIDC admin-only and excludes `Infra/state_backups`/`Infra/config` from indexing; d4ta-flow is behind Authelia and is the backup tool. | Either app becomes unauthenticated, or a non-admin path can reach the mounts. |
| AR-13 | vps0 `dockerproxy-traefik` permits `containers/{id}/json` | Required by the Traefik Docker provider. Dozzle has logs/stats only and logtfy has its own inspect/log proxy; neither shares Traefik's proxy. | A Traefik plugin/provider change removes inspect, or Dozzle/logtfy no longer need their proxies. |
| AR-14 | Public apps without Authelia (`immich`, `nextcloud`, `jellyfin`, `navidrome`, `linkwarden`, `seerr`, `ntfy`, `open-webui`, `fmd`, `opodsync`, `tvtrack`) use their own auth | Intentional so native clients and OIDC flows work. Registration is disabled/gated where applicable (`opodsync /register.php` is behind Authelia; `ntfy` denies anonymous). | An app enables open signup, loses its own auth, or gets a public admin/default account. |
| AR-15 | vps0 SSH permits root key-only login; `ubuntu` has no NOPASSWD grant | Key-only root is the deploy path; password auth and X11 are off, allow-agent-forwarding is on, TCP forwarding is limited to the srv0 jump target (`AllowTcpForwarding local`, `PermitOpen 10.99.0.2:22`), fail2ban is active. | The key set changes, an alternate auth method is enabled, or forwarding widens beyond `10.99.0.2:22`. |
| AR-16 | Traefik can read Secrets in `edge` | The CRD and Ingress providers always start Secret informers for watched namespaces. Traefik watches only `edge`; Secrets there are `edge-tls`, cert-manager temporary material, and the Traefik Helm release metadata (chart values only). | An application Secret or non-cert workload is added to `edge`, the Role is widened, or a provider namespace changes. |
| AR-17 | `srv0` Helm release Secret contains every rendered Secret value | Normal Helm storage in `base`. Accepted to keep raw `helm upgrade`; readable by subjects with Secret read in `base` (currently cert-manager/cainjector and cluster admins); app SAs consume mounted Secrets without API read. | A `base` subject with Secret read is compromised or widened, or the chart moves off Helm. |
| AR-18 | `syncthing` runs with `hostNetwork: true` in `apps-privileged` | Required for LAN sync: local discovery is broadcast/multicast and does not cross a pod netns, and the `apps-privileged` egress baseline excludes RFC1918. hostNetwork restores direct LAN TCP and the node-loopback GUI (`ssh -L 8385:localhost:8384`). Residual: CNI NetworkPolicies do not apply, so the pod shares the node netns. It keeps non-root, `ALL` caps dropped, `RuntimeDefault`, no SA token, and a pinned image. | Another container joins this pod, a listener is added beyond 22000/21027 and the loopback GUI, the Syncthing image/entrypoint trust changes, or a second workload needs the node netns. |
| AR-20 | D4TA State Backups can exec into pods in `apps` and `base` | The daily backup finds the Postgres pod for each labelled PVC and runs `pg_dump` through `pods/exec`. The permission is a namespace-scoped Role in `apps` and `base`, bound only to `apps-privileged/d4ta-flow-backup`; the flow pod already has broad hostPath access (AR-12). | The RoleBinding widens to another namespace or resource, or the service account is used outside the backup task. |
| AR-21 | timvisee/send is publicly reachable at `send.<CLOUD_SERVICES_DOMAIN>`; share/download links are unauthenticated | Upload UI and `/api/upload` are behind Authelia; download/blob links are public by design. Files expire (5 GB max, 7-day expiry), are stored encrypted on vps0, under CrowdSec/geoblock. | Upload auth is removed, size/expiry limits are raised, or the vps0 disk nears capacity. |
| AR-22 | Selected apps run in Kata microVMs: host eBPF Falco does not observe guest syscalls, and guest SELinux is disabled by Kata's default | The VM boundary isolates the host kernel and sibling pods for the listed user-facing apps and their bundled PostgreSQL/Meilisearch/Pipelines/Redis containers, including the arr-stack bundle and the Immich public API. The installer uses privileged `spc_t` one-shot Jobs instead of loading a host SELinux module, and stock `container_kvm_t` confines the VMM/virtiofsd. Because virtiofsd opens shared paths as host root, writable microVM NFS uses dedicated exports: `no_root_squash` for root-running apps (Linkwarden data, Open WebUI Pipelines, Nextcloud data, Meilisearch, FreshRSS) and `root_squash,anonuid/anongid` mappings for fixed-UID data (Linkwarden/Nextcloud Postgres 999; arr media, Immich library, read-only Immich external media, and the tvtrack SQLite volume 1000); `/exports/apps` and all other exports remain scoped to `platform.network.lanCidr` plus the pod CIDR. tvtrack is the documented SQLite-on-NFS exception: it uses rollback-journal mode (`SQLITE_JOURNAL_MODE=DELETE`), one replica, and a mapped UID 1000 export. HostPath/hostNetwork/hardware workloads stay on runc, including Jellyfin, the Immich GPU worker/ML, and the low-priority admin dashboards. | Another workload moves onto the microVM RuntimeClass, a microVM workload gains host mounts/devices/host networking, or microVM log/Falco coverage is added. |

Resolved controls that remain in force: NFS `/exports/apps` uses `root_squash`
with the six dedicated `no_root_squash` exceptions (AR-8) and the six
dedicated mapped `root_squash` exports for microVM Postgres, arr media,
Immich library/media, and tvtrack data; Home
Assistant uses the filtered `ha-dbus-proxy` (AR-9); K3s audit logging, secrets encryption, and the
PSA split are enabled (AR-10); Traefik is namespaced to `edge` with no ClusterRole
(AR-6), with its remaining Secret-read exposure recorded as AR-16. Re-review
triggers for these are the corresponding changes described in
[Platform](platform.md) and the items above.

## Reviewed controls (not findings)

- Authelia forward-auth did not accept forged `X-Forwarded-Host`,
  `X-Forwarded-Uri`, or `X-Original-URL` on either edge.
- NetworkPolicies are enforced: app→NFS/Authelia/other-namespace destinations are
  blocked; API-server and declared paths are reachable.
- Kubernetes API and kubelet returned 401 anonymously; etcd did not answer without
  mTLS. No NodePort/LoadBalancer services.
- No Critical/Emergency Falco alerts outside the reviewed known-pattern
  exceptions; CrowdSec LAPI/bouncer, AppSec, geoblock, and fail2ban are active.
- CrowdSec AppSec body inspection is skipped only for the authenticated D4TA FL0W
  upload path; geoblock, Authelia, and CrowdSec IP decisions still apply there.
- Current Secrets did not contain short/common password values; current Nextcloud,
  Grafana, and Authelia admin values did not match leaked candidates.
- OIDC clients use exact redirect URIs and secret-file references; most are
  `two_factor`; Linkwarden is intentionally `one_factor` with registration disabled.
- Edge TLS is one exact-SAN certificate on both secure listeners; private routes
  are websecure-only and carry `private-access`.
- `srv0` root is LUKS; SELinux and firewalld are active. `vps0` UFW defaults deny;
  Docker containers are unprivileged; Dozzle actions are disabled.
- The Kata microVM rollout installs with privileged `spc_t` Jobs in
  `kube-system` (or a configured `KATA_NAMESPACE`) and does not change host
  SELinux policy, booleans, or file labels; the VMM/virtiofsd use the stock
  `container_kvm_t` policy.

## Re-review commands

```bash
# Auth bypass smoke tests
curl --noproxy '*' -sk -o /dev/null -w '%{http_code} %{redirect_url}\n' \
  -H 'X-Forwarded-Host: auth.<SERVICES_DOMAIN>' https://grafana.<SERVICES_DOMAIN>/
curl --noproxy '*' -sk -o /dev/null -w '%{http_code} %{redirect_url}\n' \
  -H 'X-Forwarded-Host: auth.<CLOUD_SERVICES_DOMAIN>' https://docker.<CLOUD_SERVICES_DOMAIN>/

# RBAC checks
kubectl auth can-i --list --as=system:serviceaccount:edge:traefik
kubectl auth can-i get secrets -n base --as=system:serviceaccount:edge:traefik
kubectl auth can-i get secrets -n apps --as=system:serviceaccount:edge:traefik
kubectl auth can-i get secrets -n kube-system --as=system:serviceaccount:edge:traefik
kubectl auth can-i get secrets -n edge --as=system:serviceaccount:edge:traefik
kubectl auth can-i --list --as=system:serviceaccount:base:loki
kubectl auth can-i --list --as=system:serviceaccount:platform:srv0-alloy

# Edge / app smoke
curl --noproxy '*' -sk -o /dev/null -w '%{http_code}\n' https://tv.<SERVICES_DOMAIN>/web/
curl --noproxy '*' -sk -o /dev/null -w '%{http_code}\n' https://opodsync.<SERVICES_DOMAIN>/register.php

# vps0 host
ssh root@<VPS0_HOST> 'sshd -T | grep -E "^(passwordauthentication|permitrootlogin|x11forwarding|allowtcpforwarding|allowagentforwarding|permitopen) "; fail2ban-client status sshd; docker logs dockerproxy-traefik --tail 5; docker logs dockerproxy-ui --tail 5'
```
