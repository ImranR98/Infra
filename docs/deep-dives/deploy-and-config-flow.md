# Deploy and configuration flow

Back to [docs index](../README.md).

This page explains how a change moves through this repository: committed
templates, charts, and Compose files plus gitignored `config/`, to a live
deploy on `srv0` (K3s) or a Compose target. It assumes you know containers,
Kubernetes, and CI/CD, but not this repo's no-build, template/config-split,
HelmChart-CR, or Compose-sidecar model.

## The one-sentence version

There is **no build and no CI deploy step**: edit committed templates/charts,
fill the gitignored config, then run `helm upgrade` on `srv0` or
`systemctl restart infra-compose.service` on a Compose target; most `srv0`
releases install **`HelmChart` custom resources** that K3s installs
asynchronously, so `helm upgrade` success is only half a deploy. CI runs
`validate.sh`; local validation is optional.

```text
committed change (templates, charts, Compose, docs, scripts)
  → fill gitignored config/<TARGET>/ + generated machine facts targets/<TARGET>/compose/.env
  ├─ srv0: unlock kubeconfig → SUC → helm upgrade --install srv0 (HelmChart CRs async)
  │        → verify HelmCharts, rollouts, pods, /readyz, warnings
  └─ Compose: systemctl restart infra-compose.service
              (ExecStart runs docker compose with target env/overlay files
              up -d --remove-orphans) → containers healthy
```

Snippets use placeholders: `<TARGET>`, `<SERVICES_DOMAIN>`,
`<BASE_SERVICES_DOMAIN>`, `<CLOUD_SERVICES_DOMAIN>`, `<MAIN_PARENT_DIR>`,
`<LAN_CIDR>`, `<VPS0_HOST>`, `<OWNER>`. Never copy real values into docs or
committed files.

---

## 1. Targets, layout, and the no-build model

| Target | Role | Orchestrator | Committed files |
|---|---|---|---|
| `srv0` | Main server: K3s, storage, observability, most long-lived apps | K3s + public-exposure Compose sidecar | `chart/`, `compose/`, `config_template/`, `k3s/`, `nfs-server/` |
| `vps0` | Public VPS: public edge, public apps, public-exposure hub | Compose | `compose/`, `config_template/`, `docker-prune/`, `host-hardening/` |
| `bigpc` | Gaming PC: llama.cpp (ROCm), D4TA archive agent | Compose | `compose/`, `config_template/` |
| `pc` | Laptop: llama.cpp (Intel SYCL) | Compose | `compose/`, `compose/files/llama-models.ini` |
| `rpi` | Raspberry Pi 400: go2rtc camera stream | Compose | `compose/`, `compose/files/` |

- `scripts/` — entrypoints/helpers (`prereqs.sh`, `init-config.sh`, `validate.sh`, `check-images.sh`, `kubeconfig-unlock.sh`, K3s bootstrap/join, keygen, Renovate, restores, `common.sh`, `repos.sh`).
- `config/` — **gitignored** real values, generated WireGuard keys/confs, VPN profiles, vps0 Authelia fill-ins; absent in a fresh clone and CI.
- `docs/` — handbook pages; `.agents/skills/` — agent playbooks for Renovate onboarding/ops and Falco triage (external app-repo conventions, not deploy code).

No-build means committed files describe *structure* (charts, manifests, `HelmChart` CRs, Compose files, config templates with comments) and real values live only in `config/`. The only image built here is the NFS server (`targets/srv0/nfs-server/`), published by `.github/workflows/nfs-server-image.yml` and consumed by digest. CI (`.github/workflows/validate.yml`) only validates on pushes/PRs/manual dispatch (tools, `validate.sh srv0` with kubeconform, Renovate config validator, `actionlint`, `git diff --check`) and has no `config/` or deploy step.

### Adding a target

Create `targets/<NAME>/` with a `compose/` directory and, if it has secrets, a
`config_template/`. Add the machine to the target table in
[Architecture](../README.md#targets), run `scripts/init-config.sh <NAME>`, and
fill `config/<NAME>/`.

---

## 2. Configuration and secrets model

### 2.1 Templates → config

The repo is self-contained except for `config/`, which is gitignored and holds
every real value:

```text
targets/<TARGET>/config_template/     committed templates + comments
config/<TARGET>/                      gitignored, filled values
targets/<TARGET>/compose/.env         generated machine facts (gitignored)
```

Committed `targets/<TARGET>/config_template/` mirrors the real `config/<TARGET>/`.
`bash scripts/init-config.sh <TARGET> [--detect]` creates `config/<TARGET>/`
and copies the template with `cp -an` (never overwrites). On `srv0` only,
`--detect` sets `platform.uid` in `config/srv0/values.yaml` from `id -u`; hardware is
fixed in charts and the flag does nothing for other targets.

Per-target config files and consumers:

| Target | Files | Consumed by |
|---|---|---|
| `srv0` | `values.yaml`, `compose.env`, `public-exposure/`, `remote-access/` | the `srv0` Helm release; public-exposure Compose sidecar; preboot (`public-exposure-keygen.sh` also writes `qbittorrent.wireguard.*` into `values.yaml`) |
| `vps0` | `compose.env`, `authelia/`, `public-exposure/`, `d4ta-agent/agent.json` | Compose; rendered Authelia config; optional D4TA agent profile |
| `bigpc` | `compose.env`, `d4ta-agent/agent.json` | Compose; D4TA archive agent |
| `pc` | none | machine-fact `.env` only |
| `rpi` | none | machine-fact `.env` only |

`srv0`'s `values.yaml` is passed to the `srv0` release
(`-f targets/srv0/chart/values.yaml -f config/srv0/values.yaml`); `compose.env` goes to
the srv0 Compose sidecar with `--env-file`; the same `values.yaml` also supplies
the Renovate token and Docker Hub credentials for the CronJob and local
`renovate.sh`.

There is **no encryption or substitution step**. Filled files are final YAML/dotenv; multiline PEM/JWKS use YAML block scalars (`|`), and Helm values are not `${NAME}`-expanded. `validate.sh` rejects placeholders (`change_me`, `changeme`, `abc`, `REPLACE_ME`, `<...>`) and checks required paths: every nested YAML path and dotenv `KEY=` name from the template must be present (extra paths are ignored), flat UPPER_SNAKE top-level keys are rejected, nested YAML strings are scanned for placeholders, and other template files need existence + no placeholders. It prints **key names only, never values**.

### 2.2 Machine facts and Compose env files

Machine facts are generated, not hand-edited. `scripts/prereqs.sh` writes `targets/<TARGET>/compose/.env` (mode `0600`) for the hostname-matched local Compose target with `MY_UID` (`SUDO_UID` under sudo, otherwise 1000 for root), `DOCKER_GID`, `MY_USERNAME`, `INFRA_STATE_DIR` (normally `~/infra_state`, resolved from the invoking user's home under sudo), `STATE_ROOT` (defaults to `INFRA_STATE_DIR`), `COMPOSE_STATE_DIR` (`$STATE_ROOT/compose_live_state`), and `K3S_STATE_DIR` (`$STATE_ROOT/k3s_live_state`). `COMPOSE_PROFILES` is not generated there; it lives in `config/vps0/compose.env`, where Compose reads it to enable the optional `d4ta-agent` profile without `--profile`. Leave `~/infra_state` alone.

Compose always needs **both** env files: deployment values `--env-file config/<TARGET>/compose.env` (where a template exists) and machine facts `--env-file targets/<TARGET>/compose/.env` (facts last so they win collisions). Passing any `--env-file` disables automatic `.env` discovery, and the repo-root `.env` is not the target's `.env`; omitting facts interpolates `${MY_UID}`, `${COMPOSE_STATE_DIR}`, etc. as empty. `vps0`'s Compose files include `-f targets/vps0/compose/compose.private.yaml`, a gitignored local overlay that `prereqs.sh` chmods to `0600` only if it exists and `validate.sh` includes only when present. `pc`/`rpi` have no config env.

`prereqs.sh` installs/updates checksum-verified Helm (`HELM_VERSION`), creates state dirs, creates/chowns host bind dirs found in `docker compose config` **only when they are under `$STATE_ROOT/`** (binds outside the state tree are left alone), makes `config/` files mounted by the local Compose file readable by `$MY_UID`, seeds `${COMPOSE_STATE_DIR}/traefik/acme/acme.json` for the vps0 `/acme` mount, and installs/enables `infra-compose.service` for Compose targets other than `srv0`. Rerun it after adding state bind dirs, Compose files/overlays, or bumping pinned tooling.

### 2.3 Real files under `config/<TARGET>/`

| Path | Written/used by | Notes |
|---|---|---|
| `config/srv0/values.yaml` | The `srv0` release; Renovate local run; `public-exposure-keygen.sh` writes `qbittorrent.wireguard.*` here | Secrets, domains, paths, Authelia rules, D4TA paths, qBittorrent WG values |
| `config/srv0/compose.env` | srv0 sidecar; keygen; `preboot.sh`; `state-restore.sh` | `PUBLIC_EXPOSURE_HOST`, `PUBLIC_EXPOSURE_PORT` |
| `config/srv0/public-exposure/` | `scripts/public-exposure-keygen.sh` (umask `077`) | `server.pub`, `client.key/.pub`, `qbt.key/.pub`, `pre0.key/.pub`, `pubexp-client0.conf`; never printed |
| `config/vps0/compose.env` | vps0 Compose, `targets/vps0/authelia/render.sh` | Domains, secrets, app config, `COMPOSE_PROFILES`, `TARGET` |
| `config/vps0/public-exposure/`, `authelia/`, `d4ta-agent/` | Generated/staged files; vps0 mounts | Hub conf `pubexp-server0.conf` and `server.key/.pub`; Authelia files; optional agent.json (required when profile enabled) |
| `config/bigpc/compose.env`, `config/bigpc/d4ta-agent/agent.json` | bigpc Compose/agent | Mounted agent config |
| `config/<HOSTNAME>/remote-access/<CLIENT>.conf` | `scripts/remote-access-client.sh` | Fetched AmneziaWG profiles, `0600` (on srv0: `config/srv0/remote-access/`) |

### 2.4 Git vs gitignored, and secret rules

Committed: charts/templates, chart-owned `values.yaml` defaults,
`Chart.yaml`, `Chart.lock`, static `files/`, Compose files, config templates,
scripts, docs, and committed image pins (so Renovate tracks them).

**Values ownership:** `targets/srv0/config_template/values.yaml` owns every
deployment-configurable key consumed by the `srv0` release (including
namespaces, egress mode, bootstrap switch, app secrets/settings and the
machine-specific `d4ta` overrides). `targets/srv0/chart/values.yaml` owns only
committed chart structure: `edge.routes`, the upstream Alloy subchart blocks,
and `frigate.model.*` plus D4TA chart defaults (`images`, `resources`, `proxy`,
`flow.homeClaim`, `namespace`, `ingress.enabled`). `validate.sh` rejects
duplicate leaf keys between the template and chart values. Config values are
nested lowerCamelCase sections (`platform`, `edge`, `authelia`, per-app maps
such as `immich`, `frigate`, `qbittorrent.wireguard`); flat UPPER_SNAKE keys are
rejected by validation. Gitignored: all of `config/`,
`targets/*/compose/compose.private.yaml`, `targets/*/compose/.env`,
`targets/*/chart/charts/`, `state_backups/`, `.syncthing*` artifacts,
downloaded models (`targets/srv0/assets/*.onnx`).

Secret rules:

- Keep secrets out of chart templates and command lines; the validator prints
  key **names**, never values.
- The public-exposure keys and configs are real files under
  `config/<TARGET>/public-exposure/`; never commit them.
- Hard rule: **never put secret values in a `HelmChart` CR's
  `spec.valuesContent`** — `HelmChart` is an ordinary CR readable without Secret
  RBAC. Create a `Secret` in the outer chart from `.Values.*` and reference it
  with `env[].valueFrom.secretKeyRef` or a Secret volume (for example
  `fmd-secret`, `fmd-stats-secret`, and `freshrss-user-credentials` are native
  Secrets referenced by their Deployments).

Caveats: AR-17 in [Security](../reference/security.md#accepted-risks) accepts that the `srv0` Helm release Secret in `base` contains every rendered Secret value (keep Secret read there narrow); `chart/templates/base/security/authelia/` currently embeds `AUTHELIA_JWKS_KEY` in the HelmChart `valuesContent` because that chart lacks an external-secret path for its JWKS key (see template comment) — a visible exception, not a pattern to copy.

---

## 3. Validation: `scripts/validate.sh <TARGET>`

CI runs this on every push/PR; running it locally is optional. It does not mutate the cluster (it may build gitignored chart `.tgz` dependencies).

Checks, in order:

1. **Image policy repo-wide** (`check-images.sh`, section 7.1) — always runs.
2. **Config tree** when template and `config/<TARGET>` exist: template counterparts; `values.yaml` missing nested paths, legacy flat keys and placeholders (including nested block scalars); `compose.env` missing keys + placeholders; other files reject placeholders. Skipped with a message if `config/<TARGET>` is absent (e.g. CI).
3. **Cross-target consistency** (runs for every target): `platform.ownerEmail` must match vps0 `DOMAIN_OWNER_EMAIL` (error); `platform.domain`/`CLOUD_SERVICES_DOMAIN` should end in `.<BASE_SERVICES_DOMAIN>` (warning); when target is `vps0`, a `d4ta-agent` profile requires non-empty, placeholder-free `config/vps0/d4ta-agent/agent.json`.
4. **srv0 K3s checks** (when `targets/<TARGET>/chart` exists):
   - **Values ownership**: `config_template/values.yaml` and chart `values.yaml` files must have no duplicate leaf keys; `d4ta.ingress.host` must match `data.<SERVICES_DOMAIN>`, and `d4ta.ingress.enabled` stays false.
   - **D4TA images**: each `d4ta.images.<MODULE>` in committed `chart/values.yaml` needs tag `latest` and valid 64-hex digest.
   - **Helm** over the single `srv0` chart: `helm dependency build` when `dependencies:` exist and `charts/*.tgz` is missing or none newer than `Chart.lock`; `helm lint` and `helm template srv0` with `chart/values.yaml` + `config/<TARGET>/values.yaml` (fallback `config_template/values.yaml`), rejecting `<no value>`. Rendered app Services are checked against the shared `NO_PROXY` value.
   - **PSA labels** (Pod Security Admission): validation checks `enforce=privileged` for `platform`, `apps-privileged`, `edge`, `system-upgrade`, and for `base`/`apps` checks `enforce=baseline` plus `audit=restricted`/`warn=restricted`. The privileged namespaces' manifests also carry `audit/warn=restricted`, but validation does not check those labels.
   - **App pod security baseline** on rendered Deployments/StatefulSets/DaemonSets in `apps`: `automountServiceAccountToken: false` (except `logtfy`, `d4ta-flow`, `headlamp`); containers/initContainers need `allowPrivilegeEscalation: false`, drop `ALL`, `RuntimeDefault` seccomp.
   - `kubeconform -strict -ignore-missing-schemas` when installed (CI; host does not need it).
   - **Chart repo allowlist**: `HelmChart` `spec.repo`, OCI chart URLs, and `Chart.yaml` dependency repos must exactly match the allowlist in `scripts/lib/validate/helm.sh` (`file://` local deps allowed).
   - **Resource tiers**: raw `memory:`/`cpu:` keys in chart templates and chart `values.yaml` are rejected; the two upstream Alloy subchart blocks in `chart/values.yaml` are the only exception. Use `infra.resources` tiers/deviations.
5. **Compose** (when `targets/<TARGET>/compose` exists): if `config/<TARGET>` exists, every `../../../config/...` mount source in `compose*.yaml` (including split files and `compose.private.yaml`) must exist; if `docker compose` and real env files exist (including `targets/<TARGET>/compose/.env`), run `docker compose ... config --quiet` with config env (if present), all present Compose files, and machine facts. Skips without gitignored files.
6. **Shell/YAML/docs style** when installed: `shellcheck` over `scripts/` and `targets/` `*.sh`; `yamllint` (`.yamllint`) over all non-template YAML under `targets/` (config templates, chart values/Chart files, static `files/`, Compose files; Helm `templates/` are covered by `helm lint`); relative Markdown links in `docs/` and root docs must resolve. Validation lives in `scripts/validate.sh` + `scripts/lib/validate/*.sh`.

Targets: `srv0` gets K3s/Helm + config + compose checks; `vps0` config + compose (including private overlay) + cross-target; `bigpc` config + compose; `pc`/`rpi` compose only (all get repo-wide image/shell/YAML checks). Validation renders the `srv0` chart (including the D4TA and Alloy dependencies) but not upstream `HelmChart` CRs, and Compose rendering is skipped without real env files — run it on the target checkout before deploying.

---

## 4. `srv0` K3s deploy architecture

### 4.1 Control plane, node scripts, labels, kubeconfig

One control plane with embedded etcd (`cluster-init: true`), kept multi-node-capable. Shared settings in `targets/srv0/k3s/server-config-common.yaml`: `flannel-backend: wireguard-native`; `disable: [traefik]` (self-managed Traefik in `edge`); `selinux: true`; `write-kubeconfig-mode: "0600"` (root-only admin kubeconfig); `secrets-encryption: true`; API audit policy/log args (host-local `/var/lib/rancher/k3s/server/logs/audit.log`, 7 days/7 files/100 MiB, not shipped to Loki); stretched leader-election lease tolerances.

| Script | Role |
|---|---|
| `k3s-server.sh` | On node: prep, install K3s only if missing (`get.k3s.io`, skip start), write `config.yaml` (node IP, `cluster-init: true`, shared config) + audit policy, start `k3s`, wait token/API, label node, install Kata runtime (`--skip-kata` opts out) |
| `k3s-node-prep.sh` | Root on node: sysctls, firewalld/UFW ports (80/443/6443/2379/2380/5001/8472udp/51820-21udp/10250), trusted pod/service/VPN CIDRs, drop 9100, server-only control-plane I/O protection |
| `k3s-join.sh` | On control plane: streams prep + installer over SSH (token via stdin), role `agent`/`server`, waits Ready, optionally labels the joining node `hostpath-main` (does not remove the label from an old node), installs Kata runtime on the joined node (`--skip-kata` opts out) |

Labels: `infra.local/hostpath-main=true` pins local `hostpath` PVs, NFS server, `local-apps` storage, Main-tree workloads; it must be a singleton. `k3s-join.sh --hostpath-main` only sets the label on the joining node — it does not remove it from the previous node, so remove the old label manually when replacing that node. `infra.local/external-exposed=true` selects the node for Traefik and edge-facing workloads. The installer only runs when `k3s` is missing so it never fights `system-upgrade-controller` (SUC), which owns upgrades via `Plan` CRs in `chart/templates/base/cluster/system-upgrade.yaml` (`server-plan`/`agent-plan`, currently `v1.37.4+k3s1`; `rancher/k3s-upgrade` is intentionally tagless). The SUC controller is installed from the pinned official Rancher release (`SUC_VERSION=v0.21.1`), and its `system-upgrade` namespace is labeled privileged before base deploy.

Kubeconfig: `/etc/rancher/k3s/k3s.yaml` stays root-only (`0600`). Run `bash scripts/kubeconfig-unlock.sh` as your user in a long-lived terminal: it grants a named-user read ACL (explicit mask `m::r` so k3s's `chmod 0600` does not nullify it), symlinks `~/.kube/config` to it, and holds until Ctrl-C (removing the symlink only if it still targets the k3s file, and the ACL). It refuses to overwrite a regular `~/.kube/config`, warns if `KUBECONFIG` is set, refuses root, and self-heals every 15s if k3s rewrites the kubeconfig, exiting loudly if sudo credentials expire. `--lock` cleans a leftover unlock after a crash. Never restore group/world access or create a permanent `KUBECONFIG`.

### 4.2 Single chart, dependencies, namespaces/PSA, order

The single `srv0` release (namespace `base`) uses committed
`targets/srv0/chart/values.yaml` plus `config/srv0/values.yaml` (later `-f`
wins):

| Release | Chart | Namespace | Contents |
|---|---|---|---|
| `srv0` | `targets/srv0/chart/` | `base` | Namespaces, NetworkPolicies, hostPath PVs/PVCs, storage classes/CSI, NFS server, Authelia, cert-manager, CrowdSec, Falco, device plugin, monitoring, Renovate, VPN, self-managed Traefik HelmChart CR, native app workloads and upstream app HelmChart CRs, D4TA, `edge-tls`, edge Middlewares/rate limits, IngressRoutes, ExternalName aliases |

The chart's shared Helm helpers live in `chart/templates/_*.tpl`:
`infra.resources` tiers, `infra.proxy*`/`infra.noProxy`, derived paths, and
NetworkPolicy baselines. Validation rejects raw `memory`/`cpu` keys in
templates and chart values, except the two upstream Alloy subchart blocks in
`chart/values.yaml`; it also checks `infra.noProxy` covers every rendered app
Service. Dependencies build into gitignored `chart/charts/`: upstream `alloy`
twice (aliases `alloy-metrics`/`alloy-logs`, 1.17.0) and OCI `d4ta` (0.1.9).
`Chart.lock` is committed, `chart/charts/*.tgz` is not; validation runs
`helm dependency build` as needed and deploy uses `--dependency-update`. After
editing `Chart.yaml`, refresh `Chart.lock` with `helm dependency update`.
Template layout: `chart/templates/base/{cluster,network,storage,security,services,observability}/`,
`chart/templates/apps/` (one app per file/folder, plus `d4ta/`), and
`chart/templates/edge/`; all baseline NetworkPolicies live in
`chart/templates/base/network/`, while app-specific destination ingress policies
stay with the app template.

Namespaces and PSA (Pod Security Admission), rendered by `cluster/namespaces.yaml` (validation checks the `enforce` labels for all six and `audit/warn` for `base`/`apps`):

| Namespace | PSA enforce | audit/warn | Examples |
|---|---|---|---|
| `base` | `baseline` | `restricted` | cert-manager, Authelia, Grafana, Prometheus, Loki, ntfy, egress-proxy, Renovate |
| `apps` | `baseline` | `restricted` | baseline app workloads (Jellyfin, Immich, Nextcloud, Linkwarden, arr stack) |
| `platform` | `privileged` | `restricted` | nfs-server, Falco, device plugin, remote-access, health exporter, CrowdSec, k8s-monitoring, local-path provisioner |
| `apps-privileged` | `privileged` | `restricted` | D4TA, Home Assistant, FileBrowser, Frigate, Mosquitto, OpenCanary, qBittorrent, Syncthing |
| `edge` | `privileged` | `restricted` | Traefik DaemonSet (hostPorts) |
| `system-upgrade` | `privileged` | `restricted` | SUC jobs |
| `kube-system` | K3s system namespace | — | K3s components/helm-controller |

New privileged workloads go in `platform`/`apps-privileged`, never
`base`/`apps`. Native app workloads keep no token automount unless using the
API, `allowPrivilegeEscalation: false`, drop `ALL`, `RuntimeDefault` seccomp.

Run the exact unlock, validation, SUC, Traefik-CRD, and
`helm upgrade --install` commands from the canonical
[Operations: deploy](../reference/operations.md#deploy) block (keep that copy
updated; this page intentionally does not duplicate it). Points to remember:

- The `srv0` chart creates all namespaces and resources in one release; apply
  the SUC controller before first install (only when `SUC_VERSION` changes).
- Run `scripts/apply-traefik-crds.sh` before the first `srv0` install and
  before any Traefik chart bump.
- The first `srv0` upgrade after a kubectl-applied state needs
  `--take-ownership`; normal upgrades do not.
- When an existing resource changes owning release (for example during a chart
  consolidation), update its Helm ownership metadata and use
  `--take-ownership --force-conflicts`; recreate immutable-selector workloads
  when the release name in their selector labels changes.

### 4.3 Upstream `HelmChart` CRs: asynchronous installs

A release renders ordinary resources *and* `HelmChart` CRs (`apiVersion: helm.cattle.io/v1`) asking K3s's helm-controller to install an upstream chart (`spec.chart`, `repo`, `version`, `targetNamespace`, `valuesContent`, often `failurePolicy: abort`). `helm upgrade srv0` returns once outer objects are applied; it does not wait for upstream installs. For each CR the controller runs a `helm-install-<CHART>` Job with installer identity `helm-<CHART>` ServiceAccount and `helm-<NS>-<CHART>` ClusterRoleBinding.

`HelmChart` CRs here:

- `srv0`: `authelia`, `cert-manager`, `crowdsec`, `csi-driver-nfs`, `descheduler`, `falco`, `local-apps-provisioner` (OCI), `k8s-monitoring`, `loki`, `prometheus`, `traefik`, `homeassistant`, `immich` (OCI).

All other apps are native manifests in `chart/templates/apps/` (arr-stack,
filebrowser, fmd, fmd-stats, freshrss, frigate, headlamp, jellyfin, linkwarden,
llama-cpp, logtfy, mosquitto, navidrome, nextcloud, nextcloud-oidc hook,
open-webui, opencanary, opodsync, qbittorrent, syncthing, yamtrack, plus the
Immich/seed hooks) or rendered by the `d4ta` chart dependency. Grafana is native in `chart/templates/base/observability/grafana.yaml`; the old `grafana` Helm release has been retired. A CR's `metadata.namespace` can differ from `spec.targetNamespace` (e.g. `traefik` CR in `base`, installs in `edge`).

After a `HelmChart` upgrade, drop stale installer identities using the cleanup snippet in [Operations: deploy](../reference/operations.md#deploy). Keep completed `helm-install-*` Jobs; deleting one makes the controller recreate the Job/SA/CRB trio.

A stale Helm release uninstall once deleted a cluster-scoped binding and silently froze workload metrics. After every base deploy run `kubectl auth can-i --as=system:serviceaccount:platform:k8s-monitoring-kube-state-metrics list pods --all-namespaces` (must print `yes`). Be cautious uninstalling/reinstalling releases to "fix" async state; Helm can delete cluster-scoped objects it tracks.

Traefik CRDs: the upstream chart's `crds/` installs them on first install, but Helm never upgrades CRDs on later upgrades; the repo keeps no CRD copy. `scripts/apply-traefik-crds.sh` reads the pinned Traefik chart version from `targets/srv0/chart/templates/base/network/traefik.yaml`, fetches that chart's CRDs with `helm show crds`, and applies them server-side with `--force-conflicts`. Run it before a Traefik chart bump — and before the first `srv0` deploy, since the `srv0` chart owns the Traefik `HelmChart` CR. The Traefik `HelmChart` sets `forceConflicts: true` so the chart reconciles field ownership after the out-of-band CRD update.

### 4.4 Verify a `srv0` deploy

Use the canonical verification commands in [Operations: verify](../reference/operations.md#verify) instead of duplicating them here.

Also check `kubectl -n edge get certificate edge-tls` and `kubectl -n edge get ingressroute,middleware`. `get helmcharts` lists CRs, not install health — check install Jobs/pods/Warning events too; validation does not render upstream `HelmChart` CRs, so upstream chart failures appear here. Never paste `helm get values`/`helm get manifest` or Secret `-o yaml` output (AR-17 values can be included).

---

## 5. Compose targets deploy

`scripts/prereqs.sh` installs a per-host `infra-compose.service` with the
canonical per-target `docker compose` flags from
[Operations: Compose targets](../reference/operations.md#compose-targets)
(deployment env where present, all Compose files including `vps0`'s private
overlay, and generated machine-fact `.env`). Deploy/update by restarting that
service on the target host.

Repeat the flags for `ps`, `logs -f`, `down`, and `up -d <SERVICE>`.
`--remove-orphans` on vps0 removes containers from removed/renamed services.

Config patterns (vps0: `targets/vps0/compose/compose.yaml` includes
`compose.configs.yaml` + `compose.{edge,apps}.yaml`):

- **Inline `configs:` with `content:`** — `traefik_dynamic`, CrowdSec
  notifications/whitelists, `logtfy_config` live in
  `targets/vps0/compose/compose.configs.yaml` and use `${VARS}` interpolated
  from `--env-file` (e.g. `${CLOUD_SERVICES_DOMAIN}`,
  `${CROWDSEC_BOUNCER_KEY}`, `${TARGET}`). Literal container `$` is escaped as
  `$$`. Edit that file to change these.
- **Real `config/` file mounts** — vps0 public-exposure hub conf,
  `config/vps0/authelia/users_database.yml`, `config/vps0/d4ta-agent/agent.json`;
  srv0 sidecar client conf; bigpc agent.json.
- **Committed static files** — `targets/<TARGET>/compose/files/` bind-mounted
  read-only (CrowdSec files, logrotate, Plausible ClickHouse config,
  public-exposure scripts/forwards.conf, rpi go2rtc, pc llama-models.ini). Note
  that vps0 Authelia's `targets/vps0/authelia/configuration.base.yml` is **not**
  bind-mounted; the render script reads it on the host and writes the rendered
  config under `$COMPOSE_STATE_DIR/authelia/config/` (below).

vps0 Authelia is assembled by `targets/vps0/authelia/render.sh` on vps0:
concatenates `targets/vps0/authelia/configuration.base.yml` +
rules from `config/vps0/authelia/access_control.yml` + `${...}` values from
`config/vps0/compose.env` into
`$COMPOSE_STATE_DIR/authelia/config/configuration.yml` (`0600`). Run it before
restarting `infra-compose.service` after changing Authelia rules/env.

Editing committed Compose or `config/` env values takes effect on the next
`systemctl restart infra-compose.service` (Compose recreates changed
containers; rerun `scripts/prereqs.sh` first if Compose file paths/overlays
changed). After a Compose deploy that replaced an image, prune
with `sudo docker image prune -af --filter until=336h` (vps0 also runs it
monthly via `targets/vps0/docker-prune`; Kubernetes uses kubelet GC).

---

## 6. Change walkthroughs

| Goal | Edit | Validation (optional/CI) | Deploy/verify |
|---|---|---|---|
| Add/change `srv0` app | `chart/templates/apps/<app>.yaml` (or folder) and/or `values.yaml`; template + `config/srv0/values.yaml` for new values/secrets; `edge.routes` for hostname | `bash scripts/validate.sh srv0` | unlock; `helm upgrade --install srv0 ...`; verify HelmCharts/rollouts |
| Add/change route | `chart/values.yaml` `edge.routes`; middlewares in `edge-middlewares.yaml`/`rate-limits.yaml`; vps0 app labels in vps0 Compose | `validate.sh srv0` (and `vps0` if touched) | `helm upgrade --install srv0 ...`; edge-tls reissues; wait Certificate Ready |
| Bump upstream chart / add HelmChart CR | chart template `HelmChart` `spec.version` (and pinned app image tag if needed); `Chart.yaml`/`Chart.lock` for deps; Traefik bump needs CRD helper | `validate.sh srv0` | Traefik: `apply-traefik-crds.sh` before `srv0`; deploy the release; cleanup installer identities; verify |
| Change platform/base resource | `chart/templates/base/<subdir>/*.yaml`, `chart/values.yaml`, or `chart/files/` (alerting/Falco) | `validate.sh srv0` | `helm upgrade --install srv0 ...`; verify async HelmCharts/rollouts/events |
| Change Compose app / vps0 dynamic config | `targets/<TARGET>/compose/compose.yaml` + split `compose.<domain>.yaml`/`compose.configs.yaml` + `files/`; new vars in `config_template/compose.env` + `config/<TARGET>/compose.env` | `validate.sh <TARGET>` | restart `infra-compose.service` (rerun `prereqs.sh` if overlays/paths changed); prune old images on vps0 |
| Rotate/change secret | `config/<TARGET>/...`; update template too for a new key; vps0 Authelia rules re-render | `validate.sh <TARGET>` | redeploy owning release or restart `infra-compose.service`; keygen for tunnel keys |
| Add/update app image | committed pin (template/Compose/D4TA values); app repo publishes digest | `check-images.sh` / `validate.sh` | merge Renovate Infra PR after review/validate, then deploy owner |

**srv0 app.** Prefer an official upstream chart; otherwise write a native
manifest in `chart/templates/apps/`. Create Secrets in the outer chart from
`.Values` keys (add to `config_template/values.yaml` + `config/srv0/values.yaml`),
reference via `secretKeyRef`; never put secrets in `valuesContent`. Use
`infra.resources` tiers and `infra.local/*` devices only. Keep the pod-security
baseline and add NetworkPolicies (destination ingress policy is the app-to-app
boundary). Pick egress: strict `:3128` (`egress-proxy-env`), broad `:3129`
(`egress-proxy-broad-env`), or direct; label `egress-proxy: "true"` only when
ready to lose direct egress under `platform.network.egressProxyMode: enforce`.
Pin images tag+digest; label backup PVCs `auto-backup: "true"`. Add
`edge.routes` if exposed. Validate and deploy `srv0`; verify.

**Route.** `chart/values.yaml` `edge.routes` is the only srv0 hostname
inventory: each `<LABEL>` key becomes `<LABEL>.<SERVICES_DOMAIN>`, generating
`edge-tls` SANs, IngressRoutes, and ExternalName services
`<NAMESPACE>-<NAME>` in `edge`. Set `exposure: public` (websecure +
websecure-proxy) or `private` (websecure only, auto `private-access`
`ipAllowList` for `<LAN_CIDR>` + `10.100.0.0/24`), `service: {name,namespace,
port}` (or `internal: api@internal`), optional path `rules`, `private: true`,
`proxy: true`. Define new middlewares in
`edge-middlewares.yaml`/`rate-limits.yaml`. For vps0 apps add labels in
`targets/vps0/compose/compose.apps.yaml` (edge/auth services in `compose.edge.yaml`). Choose auth deliberately (Authelia
forward-auth, app-native, or private-only; don't wrap HTTP Basic Auth apps with
Authelia — see Security). Validate and deploy `srv0`; the next deploy
reissues the exact-SAN certificate (no wildcards/per-app certs).

**Upstream chart / HelmChart CR.** Edit `spec.version` (and pinned
`image.repository`/`image.tag` for app-version-sensitive charts) in the CR
template; repos are allowlist-enforced. New CRs need `metadata.namespace`,
`spec.targetNamespace`, `failurePolicy: abort`, pinned version, no secrets in
`valuesContent`. For dependency changes run `helm dependency update`, commit
`Chart.lock`, validate. Traefik bumps: `bash scripts/apply-traefik-crds.sh`
before `srv0`. Validation does not render upstream `HelmChart` CRs, so upstream chart
errors appear after deploy in helm-controller Jobs/pods; run installer cleanup
and verify.

**Platform/base resource.** Edit `chart/templates/base/<subdir>/*.yaml` or `files/`
(alerting in `files/alerting/`, Falco in `files/falco-custom-rules.yaml`, egress allowlists in
`targets/srv0/chart/templates/base/network/egress-proxy.yaml`, NetworkPolicies in `targets/srv0/chart/templates/base/network/ingress-*.yaml`/`*-egress.yaml`,
monitoring values in `observability/k8s-monitoring.yaml`/`observability/loki.yaml`/`observability/prometheus.yaml`). Keep `infra.resources` and PSA rules;
new privileged workloads go in `platform`/`apps-privileged`. Validate, deploy
`srv0`, verify async HelmCharts/rollouts. After alerting changes check
Grafana provisioning/rule health per Operations; don't edit provisioned rules
in the UI.

**Compose/vps0 dynamic config.** Edit `targets/<TARGET>/compose/compose.yaml`,
`compose.<domain>.yaml`, `compose.configs.yaml`, or `files/`, pin new images, add
new vars to `config_template/compose.env` + `config/<TARGET>/compose.env` (never
hand-edit `targets/<TARGET>/compose/.env`). vps0 Traefik dynamic config is the
inline `configs.traefik_dynamic.content` block in `compose.configs.yaml`;
service labels in `compose.{edge,apps}.yaml` define vps0 routers. For Authelia
edit `config/vps0/authelia/`, run `bash targets/vps0/authelia/render.sh` on
vps0, then deploy. Rerun `prereqs.sh` if you added host bind dirs or Compose
files/overlays. Validate and deploy by restarting `infra-compose.service` on
the target.

**Secret rotation.** Update `config/<TARGET>/...` (template first for new keys).
Validate (key names only). Redeploy the owning release/target. Startup-read
Secrets with checksum annotations (Authelia, ntfy, Linkwarden, Nextcloud) roll
pods; otherwise restart the consumer per template comments; some DB passwords
need an in-app DB update (e.g. Linkwarden `ALTER USER`). Tunnel keys:
`public-exposure-keygen.sh` on srv0 (idempotent; `--force` invalidates every
client profile until confs/values redeploy; copy
`config/vps0/public-exposure/pubexp-server0.conf` to vps0 and redeploy both
sides). VPN profiles: `remote-access-client.sh <CLIENT>` on an unlocked host
(writes `config/<HOSTNAME>/remote-access/<CLIENT>.conf` `0600`, or `--stdout`).
Authelia access-rule edits also need the render script.

**App repo/image.** Add `<OWNER>/<REPO>` to `renovate.appRepos` in
`config/srv0/values.yaml` (template counterpart). The CronJob renders
`renovate.infraRepo`/`renovate.appRepos` into its `renovate-secrets`; on-demand
`scripts/renovate.sh` reads them via `scripts/repos.sh`. App repo CI/publish
runs there; the next Renovate pass opens an Infra digest PR. Review, validate,
merge, deploy. Never hand-pin an app digest; if missing after publish run
`bash scripts/renovate.sh infra` and check the app's published tag/digest.

---

## 7. Image pinning and the Renovate update flow

### 7.1 `scripts/check-images.sh` policy

Scans raw YAML `image:` refs under `targets/` (excluding
`compose.private.yaml`) and Dockerfile `FROM` refs; templated refs (`$`/`{{`)
are skipped. Explicit tag required except `rancher/k3s-upgrade` (SUC derives
tag from Plan `version`); exact tags need a digest (`@sha256:...`; the script
checks for that substring/non-empty digest, not 64-hex length — only D4TA's
split values in `validate.sh` get a 64-hex check), except
`ghcr.io/blakeblackshear/frigate` (variant-aware GitHub-releases manager) and
`ghcr.io/immich-app/immich-server` (the raw worker shares the chart's
GitHub-releases-managed tag);
floating tags (`latest`, `stable`, `release`, `alpine`, bare major,
major+suffix like `3-alpine`, minor-only like `12.4`, llama.cpp channels) are
allowed only for channel-only packages and still need a digest. Channel-only
includes `ghcr.io/<OWNER>/*` first-party images, LinuxServer, `llama.cpp`,
Bitnami postgres/redis/kubectl, and the script's allowlist; `fedora` and
`jellyfin/jellyfin` may use major tags (still digest-pinned). Chart
`repository`/`tag` values are out of scope for `check-images` (Renovate tracks
them); D4TA's split values are checked by `validate.sh`. The check is
repo-wide and also runs inside `validate.sh`.

### 7.2 Renovate runners

Scheduled runner: `renovate-daily` CronJob in `base`
(`targets/srv0/chart/templates/base/services/renovate.yaml`). Six-hourly
(`0 */6 * * *`, `America/Toronto`), `concurrencyPolicy: Forbid`,
`startingDeadlineSeconds: 3600`, `activeDeadlineSeconds: 7200`, one retry;
digest-pinned `renovate/renovate:<VERSION>@sha256:...`; hardened non-root pod;
`2xlarge` resources. Secrets `renovate-secrets`/`renovate-ntfy-token` supply
`RENOVATE_TOKEN`, `RENOVATE_REPOSITORIES` (`INFRA_REPO,APP_REPOS`),
`RENOVATE_HOST_RULES` (Docker Hub creds when set), `RENOVATE_GIT_AUTHOR`, and
the ntfy token from `config/srv0/values.yaml`. CronJob env also sets
`RENOVATE_PLATFORM=github`, `RENOVATE_AUTODISCOVER=false`,
`RENOVATE_ONBOARDING=false`, `RENOVATE_REQUIRE_CONFIG=required`, cache TTL
override `{"datasource-docker-hub-cache":10080}`,
`RENOVATE_DOCKER_MAX_PAGES=10`, and ntfy URL/topic
`<TARGET>_services_renovate`; the local script sets the overlapping subset
(onboarding/require-config/cache/pages/docker max pages) but does not export
`RENOVATE_PLATFORM`/`RENOVATE_AUTODISCOVER` or ntfy vars, exports
`RENOVATE_HOST_RULES` only when both Docker Hub vars are set, and for `all`
uses `APP_REPOS,INFRA_REPO` order (CronJob: `INFRA_REPO,APP_REPOS`). The
container runs `targets/srv0/chart/files/renovate-run.sh`
(ConfigMap `renovate-scripts`): run Renovate, then best-effort
`renovate-notify.js --since <START>` posts an ntfy summary of fresh/updated
`deps` PRs; notifier failure does not change Renovate's exit code (failed runs
still alert via Grafana job-failed/stale rules). It does not merge or wait; a
manual CronJob can be started with
`kubectl -n base create job --from=cronjob/renovate-daily <NAME>`.

On-demand: `scripts/renovate.sh [apps|infra|all|clear-cache] [options]`.
`apps`/`infra`/`all` read repo sets from `config/srv0/values.yaml` via
`scripts/repos.sh`; `clear-cache` deletes
`${RENOVATE_CACHE_DIR:-$HOME/.cache/infra-renovate}/renovate` without
credentials. The script exports the overlapping env subset described above
(not identical to the CronJob), derives git author from repo config, uses a
temporary `HOME` (avoids personal git signing) while keeping caches under the
real home, and runs the same Renovate version parsed from `services/renovate.yaml` via
`npx`. Never print/commit the token.

### 7.3 Shared preset, Infra root config, what is managed

`renovate-preset.json` is extended by app repos via
`github><OWNER>/Infra//renovate-preset`. It extends `config:recommended`,
`docker:pinDigests`, `helpers:pinGitHubActionDigests`, `:configMigration`;
sets `rangeStrategy: replace`, OSV alerts, Dependency Dashboard, `deps` label,
base `automerge: false`, PR limits 10, squash `automergeType: pr`,
`platformAutomerge: false`, Monday lockfile maintenance; groups `vite` +
`@vitejs/plugin-react`; sets `automerge: true` for non-major types (`minor`,
`patch`, `pin`, `digest`, `pinDigest`, `lockFileMaintenance`) and groups
non-major npm/Python/Docker/GitHub Actions/pre-commit updates; majors set
`dependencyDashboardApproval: true`, `automerge: false`.

Per docs and agent skills, app non-major PRs normally auto-merge after the
repo's required check (usually `test`, or `validate` for config-only repos;
branch protection/auto-merge settings live in the app repos), majors wait on
the dashboard, and merging an image-bearing repo on the default branch
publishes a GHCR image (tests, build/verify, promote tag such as `latest`;
workflow-only changes are path-ignored and publish nothing, and config-only
repos have no image); the next Infra Renovate pass turns the new digest into
an Infra PR. The Infra repo cannot verify app-repo workflows or branch
protection (they live outside this checkout). The only local image build
workflow is
`.github/workflows/nfs-server-image.yml` (PRs build/test without pushing;
`master`/dispatch builds a GHCR candidate, verifies by digest, promotes the
tag with `buildx imagetools create`, verifies the digest). Infra PRs are
**never auto-merged**: review, `validate.sh` touched targets, merge, deploy.
The `renovate` skill documents the full cross-repo workflow.

Root `renovate.json` (`automerge: false`, Dependency Dashboard, `deps` label,
`extends: ["helpers:pinGitHubActionDigests"]`) adds custom managers for this
repo's formats: K3s image refs (multi-line repository/tag plus separate
digest, single-line `image:`) under `targets/srv0/chart/templates/`;
Immich machine-learning and Frigate via GitHub
releases (generic Docker deps disabled to preserve variants); `HelmChart` CR
chart versions for OCI (Docker datasource) and classic `chart:`+`repo:` (Helm
datasource); Plan k3s versions via `k3s-io/k3s` GitHub releases; Traefik
plugin pins in K3s templates and vps0 Compose; Home Assistant integration/card
versions; dotdc and Grafana.com dashboards in the native Grafana provisioning
script; `KATA_VERSION` in `scripts/kata-runtime.sh`; `HELM_VERSION` in
`prereqs.sh`; `SUC_VERSION` in `docs/reference/operations.md`; D4TA images
(`repository`/`tag`/`digest`) in committed `chart/values.yaml`. Package
rules: a single `docker digests` rule (no `matchDatasources` filter) groups Docker-tool digest/pinDigest updates; isolate
`nfs source deps` (`automerge: false`); pin floating tags; disable majors for
postgres, clickhouse, fedora, helm; registry overrides for Authelia/Headlamp/
Seerr; Immich Postgres tag shape; Immich server via GitHub releases; label
digest updates `infra-digest-pin`.

Renovate manages: committed `HelmChart` chart versions, pinned app/chart image
tags/digests, D4TA committed digests, K3s Plan version, plugin/dashboard pins,
`KATA_VERSION`, `HELM_VERSION`, and `SUC_VERSION` in docs. It does **not** manage anything
under `config/`, `compose.private.yaml`, secrets, generated tunnel/VPN files,
or the NFS image rebuild (merge Dockerfile bump, workflow publishes, later
Renovate run pins the digest). Tooling pins apply only after `prereqs.sh` runs
on each machine; K3s Plan bumps are maintenance-window work after `srv0`
deploy and SUC rollout (verify the Plans and chart `HelmChart` CR values
afterward; the repo has no `HelmChartConfig` resources).

---

## 8. Failure modes and gotchas

- **Config key mismatch/rename:** validation reports missing required
  keys for `values.yaml` top-level keys and `compose.env`. Rename both template
  and config. Other files only get placeholder checks.
- **Stale chart deps:** editing `Chart.yaml` without `Chart.lock`/rebuilding
  `charts/` can deploy wrong deps. Validate builds when `.tgz` is
  missing/stale; deploy base/apps with `--dependency-update`.
- **Async HelmChart vs outer Helm:** `helm upgrade` success is not rollout
  success. Verify HelmCharts, Jobs/pods, rollout status, `/readyz`, Warning
  events; validation renders the chart but not upstream `HelmChart` CRs.
- **Order:** SUC controller before first install; Traefik CRD helper before a Traefik bump; single `srv0` release; delete
  reverse. Traefik CRDs (`apply-traefik-crds.sh`) before a Traefik bump.
- **Secrets:** never in HelmChart `valuesContent`; outer Secret +
  `secretKeyRef` or a Secret volume. AR-17 accepts rendered Secret values in
  the `srv0` release Secret; keep Secret read in `base` narrow. Authelia JWKS
  embedding is a known in-tree exception.
- **Stale release uninstall:** don't uninstall/reinstall to fix async state; a
  past uninstall deleted a cluster-scoped binding and froze KSM metrics. Run
  the SA/CRB cleanup loop, keep completed `helm-install-*` Jobs, and check the
  kube-state-metrics `kubectl auth can-i` after every base deploy.
- **Compose env omission:** any `--env-file` disables auto `.env`; pass both
  config and machine facts (facts last), plus vps0's private overlay. Don't
  edit generated `.env`; rerun `prereqs.sh` for bind-dir/UID changes.
  Clean-checkout validation skips Compose rendering.
- **Hostname mismatch:** scripts no longer check hostnames; make sure you are
  on the target host for host-local actions/deploy.
- **Kubeconfig unlock:** keep the session running; Ctrl-C removes ACL/symlink;
  `--lock` after a crash. Never widen permissions or set a permanent
  `KUBECONFIG`. If k3s rewrites the kubeconfig and clears the ACL, rerun the
  unlock script.
- **SUC/K3s:** base owns Plans; controller + namespace label first. Bumping
  SUC/Plan is maintenance-window work; re-run `kubeconfig-unlock.sh` after a
  node restart and verify Plans/HelmChart CR values (no `HelmChartConfig`
  resources exist in the repo).
- **Dry-run vs deploy:** `helm template`/`--dry-run`, `docker compose config
  --quiet`, and `validate.sh` are preflight, not runtime proof; avoid printing
  rendered charts/configs from real config (they contain secrets).
- **Accidental breakers:** changing template keys; disallowed chart repo; raw
  resources; privileged workload in base/apps or changed PSA labels; renaming
  `platform.network.namespaces.platform`/`platform.network.namespaces.appsPrivileged` without migrating
  PVCs/policies; editing k3s common config (`disable: [traefik]`, flannel,
  kubeconfig mode, encryption); skipping CRD helper on Traefik bump; editing
  `edge.routes` without deploying edge (cert SANs stale); hand-editing digests.

---

## 9. Read-only inspection and verification

Avoid commands that print Secret values or rendered real-config manifests
(never `kubectl get secret -o yaml`, `helm get values`/`manifest`, or raw
`helm template`/`docker compose config` without `--quiet`). Preflight:
`git status --short`, `bash scripts/check-images.sh`,
`bash scripts/validate.sh <TARGET>`, `git check-ignore -v` on gitignored paths.
Runtime inspection uses the canonical checks in
[Operations: verify](../reference/operations.md#verify) plus
`kubectl get nodes/ns/pods -A`, `kubectl get helmcharts -A`,
`kubectl get networkpolicy -A`, `kubectl -n edge get certificate,ingressroute,middleware`,
and read-only service logs (`grafana`, `egress-proxy`). Compose uses
`docker compose ... ps` / `logs --tail=100 <service>` / `docker ps/image ls`
with the target's env and overlay flags; avoid `inspect`/raw config output.

## 10. File map

| Concern | Where |
|---|---|
| Targets, request paths, design goals | `docs/README.md` |
| Config/secrets layout, first boot | `docs/deep-dives/deploy-and-config-flow.md` sections 1–2, `AGENTS.md` |
| Validation/preflight/CI | `scripts/validate.sh`, `scripts/check-images.sh`, `.github/workflows/validate.yml` |
| Config init, shared env/readers | `scripts/init-config.sh`, `scripts/common.sh`, `scripts/repos.sh` |
| Machine prerequisites/tools | host-provided Docker/Compose + packages; `scripts/prereqs.sh` installs Helm, prepares state and `infra-compose.service` |
| K3s bootstrap/node config | `scripts/k3s-server.sh`, `scripts/k3s-node-prep.sh`, `scripts/k3s-join.sh`, `targets/srv0/k3s/server-config-common.yaml`, `targets/srv0/k3s/audit-policy.yaml` |
| Kubeconfig unlock/lock | `scripts/kubeconfig-unlock.sh` |
| Single `srv0` chart (base, apps, edge, `edge.routes`, helpers) | `targets/srv0/chart/` |
| srv0 config template / Compose sidecar | `targets/srv0/config_template/`, `targets/srv0/compose/` |
| Traefik CRD helper | `scripts/apply-traefik-crds.sh` |
| SUC Plans / K3s pins | `targets/srv0/chart/templates/base/cluster/system-upgrade.yaml`, `docs/reference/operations.md#deploy` |
| Renovate CronJob + wrappers | `targets/srv0/chart/templates/base/services/renovate.yaml`, `targets/srv0/chart/files/renovate-run.sh`, `targets/srv0/chart/files/renovate-notify.js` |
| Renovate policy/on-demand | `renovate.json`, `renovate-preset.json`, `scripts/renovate.sh`, `scripts/repos.sh` |
| Compose targets | `targets/{vps0,bigpc,pc,rpi}/compose/` (`compose.yaml` + includes, `files/`); see `targets/vps0/compose/README.md` and target READMEs |
| vps0 Authelia renderer | `targets/vps0/authelia/render.sh`, `targets/vps0/authelia/` |
| Public-exposure keys/confs | `scripts/public-exposure-keygen.sh`, `scripts/preboot.sh`, `docs/deep-dives/public-exposure-tunnel.md` |
| Remote-access profiles | `scripts/remote-access-client.sh`, `docs/deep-dives/remote-access-vpn.md` |
| NFS image build / prune | `targets/srv0/nfs-server/`, `.github/workflows/nfs-server-image.yml`, `targets/vps0/docker-prune/` |
| Deploy/verify runbook | `docs/reference/operations.md` |
| Topic deep-dives | [Platform](../reference/platform.md), [Security](../reference/security.md), [Apps](../reference/apps.md), [Edge and auth](edge-and-auth.md), [Network policies and egress](network-policies-and-egress.md), [Remote-access VPN](remote-access-vpn.md), [Storage and backups](storage-and-backups.md), [Public-exposure tunnel](public-exposure-tunnel.md) |
