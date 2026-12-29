# Security reference

Accepted risks, reviewed controls, and re-review commands. For the conceptual
walkthrough, read [Security and lessons](../guide/08-security-and-lessons.md).

## Trust boundaries and controls

- **`vps0` public edge:** Traefik on 80/443 with ACME TLS-ALPN-01, Docker
  provider behind `dockerproxy-traefik`, Authelia/CrowdSec/geoblock middlewares,
  HTTP→HTTPS redirect, log rotation, and raw TLS passthrough for `home.*`.
  SSH is key-only; password auth/X11 off, agent forwarding on, TCP forwarding
  limited to the srv0 jump target.
- **`srv0` private origin:** self-managed Traefik in `edge`, namespaced RBAC,
  `edge`-only providers, exact-SAN `edge-tls`, public/private route placement,
  `private-access` LAN/VPN allowlist, own Authelia/CrowdSec/geoblock stack.
- **Authentication:** Authelia guards forward-auth routes; OIDC apps use
  Authelia as provider; some public apps use app-native auth (AR-14). Structural
  access rules live in charts, personal users/groups in `config/`. Do not add
  personal groups to charts or combine forward-auth with Basic Auth apps.
- **AppSec/upload path:** CrowdSec AppSec inspects bodies; its
  `SecArgumentsLimit` can drop large JSON uploads. `crowdsec-bouncer-no-appsec`
  is used only on `edge.routes.data` `/flow/tasks/api/upload`; never add a
  host-wide exclusion.
- **Rate limits:** per-IP Traefik limits protect Authelia `/api`, ntfy, and
  CrowdSec/Traefik admin dashboards; they complement CrowdSec and Authelia
  regulation. Grafana and Jellyfin are exempt so cold web UI asset/API bursts
  cannot return 429; Grafana stays behind CrowdSec, geoblock, and forward-auth,
  Jellyfin behind CrowdSec and its app authentication.
- **Network:** default-deny ingress/egress, destination ingress boundary,
  two-tier egress proxy; hostNetwork Syncthing and hostPort OpenCanary are
  explicit exceptions. See [Network reference](network.md).
- **Workloads:** PSA split, native pod security baseline, Kata microVMs for
  selected user-facing apps. HostPath/GPU/hostNetwork/hardware stay on runc.
- **Secrets:** gitignored `config/`; outer-chart Secrets; HelmChart
  `valuesContent` must not contain secrets. One documented exception: Authelia
  `jwksKey` is embedded because that chart has no external-secret path (see
  [decision 0003](../decisions/0003-gitignored-config-and-secrets.md)); AR-17
  accepts Secret values in the Helm release Secret. Alloy has read-only
  cluster RBAC for pods/nodes/namespaces and pod logs (no Secrets), KSM excludes
  the secrets collector, and Prometheus runs without Kubernetes API access;
  CrowdSec cert rotation uses a narrow Role/CronJob; Traefik cannot read
  `base`/`apps` Secrets (AR-16).
- **Falco/OpenCanary:** separate detection systems; OpenCanary is a hostPort
  honeypot outside Authelia/CrowdSec posting to the shared public ntfy.sh site topic.

## Accepted risks

Review date: 2026-12-26 (AR-25 added for the deploy-only `arr-config-sync`
hook; earlier: vps0 SSH TCP forwarding narrowed to the srv0 jump target,
AR-15, 2026-12-21; tvtrack microVM on the mapped `tvtrack-data` NFS export
added to AR-14/AR-22; microVM rollout, Immich API split, and scoped NFS exports
documented 2026-12-18, AR-22; Syncthing `hostNetwork` decision reverted
2026-12-13, AR-18; FL0W upload AppSec exception added 2026-12-13). Do not
re-open an item as a new finding unless its re-review trigger has changed or
new evidence appears.

| ID | Accepted risk | Why / current state | Trigger to re-open |
|---|---|---|---|
| AR-1 | Syncthing syncs `Main/Infra` including `config/` and `state_backups/` to trusted remote devices | Owner decision; remote devices are trusted and the folder is `sendreceive`. `.stignore` excludes `current_target` and `current_target/k3s_live_state`, legacy restic locks, cookies, and sync-conflict files. | A new or untrusted Syncthing device is added, a device is lost/compromised, or backups move off encrypted storage. |
| AR-2 | Public `ImranR98/Infra` git history contains old service credentials | Owner decision. Current Nextcloud/Authelia admin hashes do not match historical values. The leaked base string still appears in a Jellyfin OpenSubtitles plugin credential in `state_backups` (third-party, low value); it is not used for cluster/edge access. | Repo visibility changes, a historical password is used for cluster/edge access, or the third-party account is reused elsewhere. |
| AR-3 | The home WAN IP is not in either CrowdSec allowlist | Owner decision. A `/.env`-style probe from home can self-ban the public edge (28-day default). | Repeated self-bans, or the WAN IP becomes static enough to allowlist safely. |
| AR-4 | vps0 Authelia `users_database.yml` has password-like comments; `db.sqlite3` is mode `0644` | Owner decision. Files live under `/root`; the DB is covered by the host/root boundary. | vps0 state moves outside `/root` or the DB is exposed to another UID/container. |
| AR-5 | Authelia password policy is disabled on both edges | Owner decision. Admin accounts use 2FA; login is rate-limited/regulated; users are trusted. | A non-admin account gets access to sensitive apps, or a weak-password incident occurs. |
| AR-7 | Alloy has cluster-scoped read-only RBAC and host mounts; kube-state-metrics watches cluster objects | KSM excludes the `secrets` collector so its role cannot list Secrets. Alloy reads pods, nodes, namespaces and pod logs only (no Secrets) and mounts host log/journal/proc/sys read-only as root with `spc_t`; Vector is metadata-only and Prometheus has no Kubernetes API RBAC. | An Alloy/KSM chart upgrade or changed RBAC/mounts. Review rendered ClusterRoles and host mounts, verify KSM and Alloy cannot read Secrets; see decision 0024. |
| AR-11 | `helm-hooks` SA can `pods/exec` any pod in `apps` | Deploy-only seed hooks need `kubectl exec` into the target app; RBAC cannot restrict `pods/exec` by pod label. The Role has no Secret permissions; hook images are digest-pinned and short-lived. | A non-deploy workload gets this SA, or hook scripts/images change. |
| AR-12 | `filebrowser` and `d4ta-flow` have broad `Main`/`infra_state` mounts | Intentional: file manager and backup orchestrator. Filebrowser is OIDC admin-only, runs as a Kata microVM and reads/writes Main through the mapped `filebrowser-main` NFS export; its config hides `Infra/state_backups`/`Infra/config` from the UI. d4ta-flow is behind Authelia and is the backup tool; it runs as `spc_t` with the full SELinux MCS category range (`s0:c0.c1023`) so its backup root can read host-mounted PVC directories carrying MCS categories. | Either app becomes unauthenticated, or a non-admin path can reach the mounts; the `filebrowser-main` export is widened or no longer reviewed. |
| AR-13 | vps0 `dockerproxy-traefik` permits `containers/{id}/json` | Required by the Traefik Docker provider. Dozzle has logs/stats only and Vector has its own inspect/log proxy; neither shares Traefik's proxy. | A Traefik plugin/provider change removes inspect, or Dozzle/Vector no longer need their proxies. |
| AR-14 | Public apps that use their own auth instead of Authelia forward-auth: srv0 `immich`, `nextcloud`, `jellyfin`, `navidrome`, `linkwarden`, `seerr`, `ntfy`, `fmd`, `opodsync`, `freshrss`, `tvtrack`/`ourtv`, and `oc` API/pairing paths (web UI paths use Authelia); bigpc `open-webui`; vps0 `plausible`, `obtainium-apps`, `shlink`, `attentiongame`, and any other public label without Authelia | Intentional so native clients/OIDC/pairing flows work. Registration is disabled/gated where applicable (`opodsync /register.php` is behind Authelia; `ntfy` denies anonymous). Check the actual route labels for current additions. | An app enables open signup, loses its own auth, or gets a public admin/default account. |
| AR-15 | vps0 SSH permits root key-only login; `ubuntu` has no NOPASSWD grant | Key-only root is the deploy path; password auth and X11 are off, allow-agent-forwarding is on, TCP forwarding is limited to the srv0 jump target (`AllowTcpForwarding local`, `PermitOpen 10.99.0.2:22`), fail2ban is active. | The key set changes, an alternate auth method is enabled, or forwarding widens beyond `10.99.0.2:22`. |
| AR-16 | Traefik can read Secrets in `edge` | CRD and Ingress providers start Secret informers for watched namespaces. Traefik watches only `edge`; Secrets there are `edge-tls`, cert-manager temporary material, and the Traefik Helm release metadata. Validation rejects application Secrets in `edge`; base/apps/kube-system Secrets are out of scope. | An application Secret or non-cert workload is added to `edge`, the Role is widened, or a provider namespace changes. |
| AR-17 | `srv0` Helm release Secret contains every rendered Secret value | Normal Helm storage in `base`. Accepted to keep raw `helm upgrade`; readable by subjects with Secret read in `base` (currently cert-manager/cainjector and cluster admins); app SAs consume mounted Secrets without API read. Authelia JWKS embedding is a known in-tree exception. | A `base` subject with Secret read is compromised or widened, or the chart moves off Helm. |
| AR-18 | `syncthing` runs with `hostNetwork: true` in `apps-privileged` | Required for LAN sync: local discovery is broadcast/multicast and does not cross a pod netns, and the `apps-privileged` egress baseline excludes RFC1918. hostNetwork restores direct LAN TCP and the node-loopback GUI (`ssh -L 8385:localhost:8384`). Residual: CNI NetworkPolicies do not apply, so the pod shares the node netns. It keeps non-root, `ALL` caps dropped, `RuntimeDefault`, no SA token, and a pinned image. | Another container joins this pod, a listener is added beyond 22000/21027 and the loopback GUI, the Syncthing image/entrypoint trust changes, or a second workload needs the node netns. |
| AR-20 | D4TA State Backups can exec into pods in `apps` and `base` | The daily backup finds the Postgres pod for each labelled PVC and runs `pg_dump` through `pods/exec`. The permission is a namespace-scoped Role in `apps` and `base`, bound only to `apps-privileged/d4ta-flow-backup`; the flow pod already has broad hostPath access (AR-12). | The RoleBinding widens to another namespace or resource, or the service account is used outside the backup task. |
| AR-21 | timvisee/send is publicly reachable at `send.<CLOUD_SERVICES_DOMAIN>`; share/download links are unauthenticated | Upload UI and `/api/upload` are behind Authelia; download/blob links are public by design. Files expire (5 GB max, 7-day expiry), are stored encrypted on vps0, under CrowdSec/geoblock. | Upload auth is removed, size/expiry limits are raised, or the vps0 disk nears capacity. |
| AR-22 | Selected apps run in Kata microVMs: host eBPF Falco does not observe guest syscalls, and guest SELinux is disabled by Kata's default | The VM boundary isolates the host kernel and sibling pods for the listed user-facing apps and their bundled PostgreSQL/Meilisearch containers, including arr-stack, the Immich public API, OpenCode, cert-manager, Authelia (with its bundled PostgreSQL/Redis), Prometheus and FileBrowser. Authelia's state uses local-apps RWO rather than NFS; FileBrowser uses the mapped `filebrowser-main` NFS export. The installer uses privileged `spc_t` one-shot Jobs instead of loading a host SELinux module, and stock `container_kvm_t` confines the VMM/virtiofsd. Because virtiofsd opens shared paths as host root, writable microVM NFS uses dedicated exports: `no_root_squash` for root-running apps (Linkwarden data, Nextcloud data, Meilisearch, FreshRSS, remote-access) and `root_squash,anonuid/anongid` mappings for fixed-UID data (Linkwarden/Nextcloud Postgres 999; arr media, Immich library, read-only Immich external media, and tvtrack 1000); `/exports/apps` and other exports remain scoped to LAN CIDR plus pod CIDR. tvtrack is the documented SQLite-on-NFS exception: rollback-journal mode (`SQLITE_JOURNAL_MODE=DELETE`), one replica, mapped UID 1000. HostPath/hostNetwork/hardware workloads stay on runc, including Jellyfin, the Immich GPU worker/ML, and low-priority admin dashboards. | Another workload moves onto the microVM RuntimeClass, a microVM workload gains host mounts/devices/host networking, or microVM log/Falco coverage is added. |
| AR-23 | The OpenCode sandbox accepts passwordless sudo inside its Kata microVM and is publicly reachable at `oc.<domain>` | Guest root/sudo is contained by the VM boundary (no host mounts/devices/host networking); apt changes are ephemeral. Edge Authelia protects web UI paths while `/api`, `/auth`, and `/openapi.json` bypass it for CLI/mobile pairing, relying on the stable OpenCode password/session auth, CrowdSec, and geoblock. Config and provider credentials are container-local on the home PVC; nothing is shared with the host. The sandbox also receives a scoped GitHub token via `GH_TOKEN`/git credential helper for private repo work; never expose or over-scope it. | OpenCode API/content becomes reachable without its own auth, the host config mount becomes writable, guest host integration is added, or the password/session boundary changes. |
| AR-24 | OpenCode has read-only cluster/observability access; the on-demand Android emulator runs with `/dev/kvm` and sudo-capable setup, exposing cluster-only unauthenticated ADB | `opencode-reader` uses an explicit read-only ClusterRole (no Secrets/exec/write) and a projected short-lived token; Prometheus/Loki and a Grafana Viewer token are narrow NetworkPolicy allows. The emulator Deployment defaults to 0 replicas; OpenCode can only scale that Deployment via `deployments/scale` with `resourceNames`, and only the opencode pod can reach emulator ADB 5555 (no LAN exposure). The emulator container has `allowPrivilegeEscalation`/minimal caps for its `/dev/kvm` chown and `infra.local/kvm` count 1; no privileged/hostNetwork/hostPath, image pinned, ephemeral `/dev/shm`/AVD state, guest software rendering (`EMULATOR_GPU=off`). Logs and cluster metadata read by OpenCode may contain sensitive data even without Secrets API access. | OpenCode RBAC gains Secrets or write/exec verbs, emulator gains privileges/host integration or is exposed beyond the pod, another workload needs KVM, or Grafana token role/admin changes. |
| AR-25 | The deploy-time `arr-config-sync` hook SA can `pods/exec` into pods in `apps` | The hook Job reconciles arr-stack API settings through `kubectl exec`; RBAC cannot restrict `pods/exec` by pod label. The Job, ServiceAccount, Role/RoleBinding and ConfigMap are Helm hook resources deleted after success, so no standing exec identity remains between deploys; there is no Secret API access, the script runs only inside arr-stack containers, and the Falco token-read exception is scoped to `arr-config-sync-apply-`. | The hook resources become non-hook/permanent, the SA gains access outside `apps` or Secret permissions, another workload uses the SA, or qBittorrent credentials/config return to the script. |

Resolved controls that remain in force: NFS `/exports/apps` uses `root_squash`
with the five dedicated `no_root_squash` exceptions (AR-8) and the six mapped
`root_squash` exports for microVM Postgres, arr media, Immich library/media,
FileBrowser Main,
and tvtrack data; Home Assistant uses the
filtered `ha-dbus-proxy` (AR-9); K3s audit
logging, secrets encryption, and PSA split are enabled (AR-10); Traefik is
namespaced to `edge` with no ClusterRole (AR-6), with remaining Secret-read
exposure recorded as AR-16. Re-review triggers are changes described in
[Platform](platform.md) and the items above.

## Reviewed controls (not findings)

- Authelia forward-auth did not accept forged `X-Forwarded-Host`,
  `X-Forwarded-Uri`, or `X-Original-URL` on either edge.
- NetworkPolicies are enforced: app→NFS/Authelia/other-namespace destinations
  are blocked; API-server and declared paths are reachable.
- Kubernetes API and kubelet returned 401 anonymously; etcd did not answer
  without mTLS. No NodePort/LoadBalancer services.
- No Critical/Emergency Falco alerts outside reviewed known-pattern exceptions;
  CrowdSec LAPI/bouncer, AppSec, geoblock, and fail2ban are active.
- CrowdSec AppSec body inspection is skipped only for the authenticated D4TA
  FL0W upload path; geoblock, Authelia, and CrowdSec IP decisions still apply.
- Current Secrets did not contain short/common password values; current
  Nextcloud, Grafana, and Authelia admin values did not match leaked candidates.
- OIDC clients use exact redirect URIs and secret-file references; most are
  `two_factor`; Linkwarden is intentionally `one_factor` with registration
  disabled.
- Edge TLS is one exact-SAN certificate on both secure listeners; private routes
  are websecure-only and carry `private-access`.
- `srv0` root is LUKS; SELinux and firewalld are active. `vps0` UFW defaults
  deny; Docker containers are unprivileged; Dozzle actions are disabled.
- The Kata microVM rollout installs with privileged `spc_t` Jobs in
  `kube-system` (or `KATA_NAMESPACE`) and does not change host SELinux policy,
  booleans, or file labels; VMM/virtiofsd use stock `container_kvm_t`.

## Re-review commands

Run with kubeconfig unlocked in another terminal, replacing placeholders:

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
kubectl auth can-i --list --as=system:serviceaccount:base:prometheus
kubectl auth can-i --list --as=system:serviceaccount:platform:alloy
kubectl auth can-i --list --as=system:serviceaccount:platform:kube-state-metrics
kubectl auth can-i get secrets -n platform --as=system:serviceaccount:platform:kube-state-metrics
kubectl auth can-i --list --as=system:serviceaccount:platform:vector
# Expected NotFound between deploys (deploy-time hook resources are deleted).
kubectl -n apps get sa,role,rolebinding,cm arr-config-sync-hook

# Edge / app smoke
curl --noproxy '*' -sk -o /dev/null -w '%{http_code}\n' https://tv.<SERVICES_DOMAIN>/web/
curl --noproxy '*' -sk -o /dev/null -w '%{http_code}\n' https://opodsync.<SERVICES_DOMAIN>/register.php

# vps0 host
ssh root@<VPS0_HOST> 'sshd -T | grep -E "^(passwordauthentication|permitrootlogin|x11forwarding|allowtcpforwarding|allowagentforwarding|permitopen) "; fail2ban-client status sshd; docker logs dockerproxy-traefik --tail 5; docker logs dockerproxy-ui --tail 5'
```
