# Deploy and configuration flow

Back to [docs index](../README.md).

This page explains how a change moves through this repository: committed
templates, charts, and Compose files plus gitignored `config/`, through
`validate.sh`, to a live deploy on `srv0` (K3s) or a Compose target. It assumes
you know containers, Kubernetes, and CI/CD, but not this repo's no-build,
template/config-split, HelmChart-CR, or Compose-sidecar model.

## The one-sentence version

There is **no build and no CI deploy step**: edit committed templates/charts,
fill the gitignored config, run `bash scripts/validate.sh <target>`, then run
`helm upgrade` on `srv0` or `docker compose up -d` on the target; most `srv0`
releases install **`HelmChart` custom resources** that K3s installs
asynchronously, so `helm upgrade` success is only half a deploy.

```text
committed change (templates, charts, Compose, docs, scripts)
  → fill gitignored config/<t>/ + generated machine facts targets/<t>/compose/.env
  → bash scripts/validate.sh <target>
      config/placeholders · compose · helm lint/template + app-template CRs
      PSA/pod security · resource tiers · images · chart repos · shell/YAML style
  ├─ srv0: unlock kubeconfig → SUC → helm base → apps → edge (HelmChart CRs async)
  │        → verify helmcharts, rollouts, pods, /readyz, warnings
  └─ Compose: docker compose --env-file config/<t>/compose.env -f targets/<t>/compose/compose.yaml
              [ -f .../compose.private.yaml ] --env-file targets/<t>/compose/.env
              up -d [--remove-orphans] → containers healthy
```

Snippets use placeholders: `<target>`, `<SERVICES_DOMAIN>`,
`<BASE_SERVICES_DOMAIN>`, `<CLOUD_SERVICES_DOMAIN>`, `<MAIN_PARENT_DIR>`,
`<LAN_CIDR>`, `<vps0-host>`, `<owner>`. Never copy real values into docs or
committed files.

---

## 1. Targets, layout, and the no-build model

| Target | Role | Orchestrator | Committed files |
|---|---|---|---|
| `srv0` | Main server: K3s, storage, observability, most long-lived apps | K3s + public-exposure Compose sidecar | `k3s-base/`, `k3s-apps/`, `k3s-edge/`, `k3s-common/`, `compose/`, `config_template/` |
| `vps0` | Public VPS: public edge, public apps, public-exposure hub | Compose | `compose/`, `config_template/`, `docker-prune/`, `host-hardening/` |
| `bigpc` | Gaming PC: llama.cpp (ROCm), D4TA archive agent | Compose | `compose/`, `config_template/` |
| `pc` | Laptop: Syncthing, llama.cpp (Intel SYCL) | Compose | `compose/`, `compose/llama-models.ini` |
| `deck` | Steam Deck: Syncthing | Compose | `compose/` |
| `rpi` | Raspberry Pi 400: go2rtc camera stream | Compose | `compose/`, `compose/files/go2rtc/` |

- `scripts/` — entrypoints/helpers (`prereqs.sh`, `init-config.sh`, `validate.sh`, `check-images.sh`, `kubeconfig-unlock.sh`, K3s bootstrap/join, keygen, Renovate, restores, `common.sh`, `config.sh`, `repos.sh`).
- `config/` — **gitignored** real values, generated WireGuard keys/confs, VPN profiles, vps0 Authelia fill-ins; absent in a fresh clone and CI.
- `docs/` — handbook pages; `.agents/skills/` — agent playbooks for Renovate onboarding/ops and Falco triage (external app-repo conventions, not deploy code).

No-build means committed files describe *structure* (charts, manifests, `HelmChart` CRs, Compose files, config templates with comments) and real values live only in `config/`. The only image built here is the NFS server (`targets/srv0/k3s-base/nfs-server-src/`), published by `.github/workflows/nfs-server-image.yml` and consumed by digest. CI (`.github/workflows/validate.yml`) only validates on pushes/PRs/manual dispatch (tools, `validate.sh srv0` with kubeconform, Renovate config validator, `actionlint`, `git diff --check`) and has no `config/` or deploy step.

### Adding a target

Create `targets/<name>/` with a `compose/` directory and, if it has secrets, a
`config_template/`. Add the machine to the target table in
[Architecture](../README.md#targets), run `scripts/init-config.sh <name>`,
fill `config/<name>/`, then run `bash scripts/validate.sh <name>`.

---

## 2. Configuration and secrets model

### 2.1 Templates → config

The repo is self-contained except for `config/`, which is gitignored and holds
every real value:

```text
targets/<t>/config_template/     committed templates + comments
config/<t>/                      gitignored, filled values
targets/<t>/compose/.env         generated machine facts (gitignored)
```

Committed `targets/<t>/config_template/` mirrors the real `config/<t>/`.
`bash scripts/init-config.sh <target> [--detect]` creates `config/<target>/`
and copies the template with `cp -an` (never overwrites), then prints next
steps. On `srv0` only, `--detect` sets `MY_UID` in `config/srv0/values.yaml`
from `$MY_UID` or `id -u`; hardware is fixed in charts and the flag does nothing
for other targets.

Per-target config files and consumers:

| Target | Files | Consumed by |
|---|---|---|
| `srv0` | `values.yaml`, `compose.env`, `public-exposure/`, `remote-access/` | the three Helm releases (`base`, `apps`, `edge`); public-exposure Compose sidecar; preboot (`public-exposure-keygen.sh` also writes `QBITTORRENT_WG_*` into `values.yaml`) |
| `vps0` | `compose.env`, `authelia/`, `public-exposure/`, `d4ta-agent/agent.json` | Compose; rendered Authelia config; optional D4TA agent profile |
| `bigpc` | `compose.env`, `d4ta-agent/agent.json` | Compose; D4TA archive agent |
| `pc` | none | machine-fact `.env` only |
| `deck` | none | machine-fact `.env` only |
| `rpi` | none | machine-fact `.env` only |

`srv0`'s `values.yaml` is passed to `srv0-base`, `srv0-apps`, and `srv0-edge`
(`-f targets/.../values.yaml -f config/srv0/values.yaml`); `compose.env` goes to
the srv0 Compose sidecar with `--env-file`; the same `values.yaml` also supplies
the Renovate token and Docker Hub credentials for the CronJob and local
`renovate.sh`.

There is **no encryption or substitution step**. Filled files are final YAML/dotenv; multiline PEM/JWKS use YAML block scalars (`|`), and Helm values are not `${NAME}`-expanded. `validate.sh` rejects placeholders (`change_me`, `changeme`, `abc`, `REPLACE_ME`, `<...>`) and checks key completeness: top-level YAML keys and dotenv `KEY=` names must exactly match the template (missing and extra/renamed keys fail); nested YAML strings are scanned for placeholders; other template files need existence + no placeholders. It prints **key names only, never values**.

### 2.2 Machine facts and Compose env files

Machine facts are generated, not hand-edited. `ensure_machine_env` (`scripts/common.sh`), called by `scripts/prereqs.sh` for the hostname-matched local Compose target, writes `targets/<t>/compose/.env` (mode `0600`) with `MY_UID` (root defaults to 1000), `DOCKER_GID`, `MY_USERNAME`, `INFRA_STATE_DIR` (normally `~/infra_state`, resolved from the checkout owner's home even under sudo), `STATE_ROOT` (defaults to `INFRA_STATE_DIR`), `COMPOSE_STATE_DIR` (`$STATE_ROOT/compose_live_state`), and `K3S_STATE_DIR` (`$STATE_ROOT/k3s_live_state`). `COMPOSE_PROFILES` is not generated there; it lives in `config/vps0/compose.env`, where Compose reads it to enable the optional `d4ta-agent` profile without `--profile`. Leave `~/infra_state` alone.

Compose always needs **both** env files: deployment values `--env-file config/<t>/compose.env` (where a template exists) and machine facts `--env-file targets/<t>/compose/.env` (facts last so they win collisions). Passing any `--env-file` disables automatic `.env` discovery, and the repo-root `.env` is not the target's `.env`; omitting facts interpolates `${MY_UID}`, `${COMPOSE_STATE_DIR}`, etc. as empty. `vps0`'s deploy command also passes `-f targets/vps0/compose/compose.private.yaml`, a gitignored local overlay that `prereqs.sh` chmods to `0600` only if it exists and `validate.sh` includes only when present; a checkout without the file fails the hard-coded deploy command. `pc`/`deck`/`rpi` have no config env.

`prereqs.sh` also installs packages, checksum-verified Helm (`HELM_VERSION`), Docker (Node only if no working Node/version manager exists), creates state dirs, creates/chowns host bind dirs found in `docker compose config` **only when they are under `$STATE_ROOT/`** (binds outside the state tree are left alone), makes `config/` files mounted by the local Compose file readable by `$MY_UID`, and tries to seed `${COMPOSE_STATE_DIR}/traefik/acme.json`. Note the ACME path mismatch: vps0 mounts the directory `${COMPOSE_STATE_DIR}/traefik/acme` at `/acme`, so Traefik writes `traefik/acme/acme.json`, while `prereqs.sh` writes the sibling `traefik/acme.json` (see [Storage and backups](storage-and-backups.md)). Rerun it after adding state bind dirs or bumping pinned tooling.

### 2.3 Real files under `config/<t>/`

| Path | Written/used by | Notes |
|---|---|---|
| `config/srv0/values.yaml` | All three `srv0-*` releases; Renovate local run; `public-exposure-keygen.sh` writes `QBITTORRENT_WG_*` here | Secrets, domains, paths, Authelia rules, D4TA paths, qBittorrent WG values |
| `config/srv0/compose.env` | srv0 sidecar; keygen; `preboot.sh`; `state-restore.sh` | `PUBLIC_EXPOSURE_HOST`, `PUBLIC_EXPOSURE_PORT` |
| `config/srv0/public-exposure/` | `scripts/public-exposure-keygen.sh` (umask `077`) | `server.pub`, `client.key/.pub`, `qbt.key/.pub`, `pre0.key/.pub`, `pubexp-client0.conf`; never printed |
| `config/vps0/compose.env` | vps0 Compose, `render-vps0-authelia.sh` | Domains, secrets, app config, `COMPOSE_PROFILES`, `TARGET` |
| `config/vps0/public-exposure/`, `authelia/`, `d4ta-agent/` | Generated/staged files; vps0 mounts | Hub conf `pubexp-server0.conf` and `server.key/.pub`; Authelia files; optional agent.json (required when profile enabled) |
| `config/bigpc/compose.env`, `config/bigpc/d4ta-agent/agent.json` | bigpc Compose/agent | Mounted agent config |
| `config/<hostname>/remote-access/<client>.conf` | `scripts/remote-access-client.sh` | Fetched AmneziaWG profiles, `0600` (on srv0: `config/srv0/remote-access/`) |

### 2.4 Git vs gitignored, and secret rules

Committed: charts/templates, machine-independent `values.yaml` defaults,
`Chart.yaml`, `Chart.lock`, static `files/`, Compose files, config templates,
scripts, docs, and committed image pins (so Renovate tracks them).
Gitignored: all of `config/`, `targets/*/compose/compose.private.yaml`,
`targets/*/compose/.env`, `targets/*/k3s-*/charts/`, `state_backups/`,
`.syncthing*` artifacts, downloaded models (`targets/srv0/assets/*.onnx`).

Secret rules:

- Keep secrets out of chart templates and command lines; the validator prints
  key **names**, never values.
- The public-exposure keys and configs are real files under
  `config/<t>/public-exposure/`; never commit them.
- Hard rule: **never put secret values in a `HelmChart` CR's
  `spec.valuesContent`** — `HelmChart` is an ordinary CR readable without Secret
  RBAC. Create a `Secret` in the outer chart from `.Values.*` and reference it
  with `env[].valueFrom.secretKeyRef` or a Secret volume. `app-template`'s
  `secrets` value is for non-sensitive chart data only. Example:
  `radarr-secret`/`sonarr-secret`/`prowlarr-secret` are rendered by
  `k3s-apps/templates/arr-apps.yaml`, while the `app-template` `HelmChart`
  `valuesContent` holds only `secretKeyRef` entries.

Caveats: AR-17 in [Security](../reference/security.md#accepted-risks) accepts that the `srv0-base` Helm release Secret in `base` contains every rendered Secret value (keep Secret read there narrow); `k3s-base/templates/authelia.yaml` currently embeds `AUTHELIA_JWKS_KEY` in the HelmChart `valuesContent` because that chart lacks an external-secret path for its JWKS key (see template comment) — a visible exception, not a pattern to copy.

---

## 3. Validation: `scripts/validate.sh <target>`

It is a preflight gate, not a deploy: it does not mutate the cluster (it may build gitignored chart `.tgz` dependencies). `require_target` **warns** (not fails) when hostname differs from `<target>`, allowing cross-target validation; host-local installers use hard-failing `require_target_host`.

Checks, in order:

1. **Image policy repo-wide** (`check-images.sh`, section 7.1) — always runs.
2. **Config tree** when template and `config/<t>` exist: template counterparts; `values.yaml` missing/extra top-level keys + placeholders (including nested block scalars); `compose.env` missing/extra keys + placeholders; other files reject placeholders. Skipped with a message if `config/<t>` is absent (e.g. CI).
3. **Cross-target consistency** (runs for every target): `DOMAIN_OWNER_EMAIL` must match between `config/srv0/values.yaml` and `config/vps0/compose.env` (error); `SERVICES_DOMAIN`/`CLOUD_SERVICES_DOMAIN` should end in `.<BASE_SERVICES_DOMAIN>` (warning); when target is `vps0`, a `d4ta-agent` profile requires non-empty, placeholder-free `config/vps0/d4ta-agent/agent.json`.
4. **srv0 K3s checks** (when `targets/<t>/k3s-base` exists):
   - **D4TA images**: each `d4ta.images.<module>` in committed `k3s-apps/values.yaml` needs tag `latest` and valid 64-hex digest.
   - **Helm** over `k3s-base`, `k3s-apps`, `k3s-edge`: `helm dependency build` when `dependencies:` exist and `charts/*.tgz` is missing or none newer than `Chart.lock`; `helm lint` and `helm template` with chart `values.yaml` + `config/<t>/values.yaml` (fallback `config_template/values.yaml`), rejecting `<no value>`; render every `HelmChart` CR with `spec.chart == app-template` from `valuesContent` so security gates cover async workloads.
   - **PSA labels** (Pod Security Admission): validation checks `enforce=privileged` for `platform`, `apps-privileged`, `edge`, `system-upgrade`, and for `base`/`apps` checks `enforce=baseline` plus `audit=restricted`/`warn=restricted`. The privileged namespaces' manifests also carry `audit/warn=restricted`, but validation does not check those labels.
   - **App pod security baseline** on rendered Deployments/StatefulSets/DaemonSets in `apps`: `automountServiceAccountToken: false` (except `logtfy`, `d4ta-flow`); containers/initContainers need `allowPrivilegeEscalation: false`, drop `ALL`, `RuntimeDefault` seccomp.
   - `kubeconform -strict -ignore-missing-schemas` when installed (CI; host does not need it).
   - **Chart repo allowlist**: `HelmChart` `spec.repo`, OCI chart URLs, and `Chart.yaml` dependency repos must exactly match the allowlist in `scripts/validate.sh` (`file://` local deps allowed).
   - **Resource tiers**: raw `memory:`/`cpu:` keys in `k3s-base|k3s-apps|k3s-edge` `templates/*.yaml` are rejected (the scan does not include `k3s-common/templates`); use `infra.resources` tiers/deviations.
5. **Compose** (when `targets/<t>/compose` exists): if `config/<t>` exists, every `../../../config/...` mount source in `compose.yaml` (and `compose.private.yaml`) must exist; if `docker compose` and real env files exist (including `targets/<t>/compose/.env`), run `docker compose ... config --quiet` with config env (if present), all present Compose files, and machine facts. Skips without gitignored files.
6. **Shell/YAML style** when installed: `shellcheck` over `scripts/` and `targets/` `*.sh`; `yamllint` (`.yamllint`) over config templates, chart values/Chart files, and `k3s-base/files`.

Targets: `srv0` gets K3s/Helm + config + compose checks; `vps0` config + compose (including private overlay) + cross-target; `bigpc` config + compose; `deck`/`pc`/`rpi` compose only (all get repo-wide image/shell/YAML checks). Validation is not exhaustive: only app-template HelmChart CRs are rendered, and Compose rendering is skipped without real env files — run it on the target checkout before deploying.

---

## 4. `srv0` K3s deploy architecture

### 4.1 Control plane, node scripts, labels, kubeconfig

One control plane with embedded etcd (`cluster-init: true`), kept multi-node-capable. Shared settings in `scripts/k3s-server-config-common.yaml`: `flannel-backend: wireguard-native`; `disable: [traefik]` (self-managed Traefik in `edge`); `selinux: true`; `write-kubeconfig-mode: "0600"` (root-only admin kubeconfig); `secrets-encryption: true`; API audit policy/log args (host-local `/var/lib/rancher/k3s/server/logs/audit.log`, 7 days/7 files/100 MiB, not shipped to Loki); stretched leader-election lease tolerances.

| Script | Role |
|---|---|
| `k3s-server.sh` | On node: prep, install K3s only if missing (`get.k3s.io`, skip start), write `config.yaml` (node IP, `cluster-init: true`, shared config) + audit policy, start `k3s`, wait token/API, label node, install Kata runtime (`--skip-kata` opts out) |
| `k3s-node-prep.sh` | Root on node: sysctls, firewalld/UFW ports (80/443/6443/2379/2380/5001/8472udp/51820-21udp/10250), trusted pod/service/VPN CIDRs, drop 9100, server-only control-plane I/O protection |
| `k3s-join.sh` | On control plane: streams prep + installer over SSH (token via stdin), role `agent`/`server`, waits Ready, optionally labels the joining node `hostpath-main` (does not remove the label from an old node), installs Kata runtime on the joined node (`--skip-kata` opts out) |

Labels: `infra.local/hostpath-main=true` pins local `hostpath` PVs, NFS server, `local-apps` storage, Main-tree workloads; it must be a singleton. `k3s-join.sh --hostpath-main` only sets the label on the joining node — it does not remove it from the previous node, so remove the old label manually when replacing that node. `infra.local/external-exposed=true` selects the node for Traefik and edge-facing workloads. The installer only runs when `k3s` is missing so it never fights `system-upgrade-controller` (SUC), which owns upgrades via `Plan` CRs in `k3s-base/templates/system-upgrade.yaml` (`server-plan`/`agent-plan`, currently `v1.37.3+k3s1`; `rancher/k3s-upgrade` is intentionally tagless). The SUC controller is installed from the pinned official Rancher release (`SUC_VERSION=v0.21.1`), and its `system-upgrade` namespace is labeled privileged before base deploy.

Kubeconfig: `/etc/rancher/k3s/k3s.yaml` stays root-only (`0600`). Run `bash scripts/kubeconfig-unlock.sh` as your user in a long-lived terminal: it grants a named-user read ACL (explicit mask `m::r` so k3s's `chmod 0600` does not nullify it), symlinks `~/.kube/config` to it, and holds until Ctrl-C (removing the symlink only if it still targets the k3s file, and the ACL). It refuses to overwrite a regular `~/.kube/config`, warns if `KUBECONFIG` is set, refuses root, and self-heals every 15s if k3s rewrites the kubeconfig, exiting loudly if sudo credentials expire. `--lock` cleans a leftover unlock after a crash. Never restore group/world access or create a permanent `KUBECONFIG`.

### 4.2 Three releases, `k3s-common`, namespaces/PSA, order

All releases use committed chart values plus `config/srv0/values.yaml` (later
`-f` wins):

| Release | Chart | Namespace | Contents |
|---|---|---|---|
| `srv0-base` | `k3s-base` | `base` | Namespaces, NetworkPolicies, hostPath PVs/PVCs, storage classes/CSI, NFS server, Authelia, cert-manager, CrowdSec, Falco, device plugin, monitoring, Renovate, VPN, Traefik HelmChart CR |
| `srv0-apps` | `k3s-apps` | `apps` | Native app manifests, app-template/upstream `HelmChart` CRs, D4TA chart dependency |
| `srv0-edge` | `k3s-edge` | `edge` | `edge-tls` Certificate, edge Middlewares/rate limits, IngressRoutes and ExternalName aliases from `EDGE_ROUTES` |

`k3s-common` is a local Helm *library* chart (`type: library`) depended on by both base and apps via `file://../k3s-common`; it holds shared `infra.resources` tiers, `infra.proxy*`/`infra.noProxy`, and derived paths. Validation rejects raw `memory`/`cpu` keys in templates. Dependencies build into gitignored `charts/`: base has `k3s-common` + upstream `alloy` twice (aliases `alloy-metrics`/`alloy-logs`, 1.16.1); apps has `k3s-common` + OCI `d4ta` (0.1.9); edge has none. `Chart.lock` is committed, `charts/*.tgz` is not; validate runs `helm dependency build` as needed and deploy uses `--dependency-update` for base/apps. After editing `Chart.yaml`, refresh `Chart.lock` with `helm dependency update`.

Namespaces and PSA (Pod Security Admission), rendered by `namespaces.yaml` (validation checks the `enforce` labels for all six and `audit/warn` for `base`/`apps`):

| Namespace | PSA enforce | audit/warn | Examples |
|---|---|---|---|
| `base` | `baseline` | `restricted` | cert-manager, Authelia, Grafana, Prometheus, Loki, ntfy, egress-proxy, Renovate |
| `apps` | `baseline` | `restricted` | baseline app workloads (Jellyfin, Immich, Nextcloud, Linkwarden, arr stack) |
| `platform` | `privileged` | `restricted` | nfs-server, Falco, device plugin, remote-access, health exporter, CrowdSec, k8s-monitoring, local-path provisioner |
| `apps-privileged` | `privileged` | `restricted` | D4TA, Home Assistant, FileBrowser, Frigate, Mosquitto, OpenCanary, qBittorrent, Syncthing |
| `edge` | `privileged` | `restricted` | Traefik DaemonSet (hostPorts) |
| `system-upgrade` | `privileged` | `restricted` | SUC jobs |
| `kube-system` | K3s system namespace | — | K3s components/helm-controller |

New privileged workloads go in `platform`/`apps-privileged`, never `base`/`apps`. Native app workloads keep no token automount unless using the API, `allowPrivilegeEscalation: false`, drop `ALL`, `RuntimeDefault` seccomp.

Order: **base → apps → edge** (edge needs base's `edge` namespace and cert-manager CRDs/ClusterIssuer; base/apps services feed edge aliases/routes); delete reverse **edge → apps → base**. Commands from [Operations](../reference/operations.md#deploy):

```bash
bash scripts/kubeconfig-unlock.sh    # one terminal; stays until Ctrl-C

# another terminal
bash scripts/validate.sh srv0

SUC_VERSION=v0.21.1
kubectl apply --server-side --force-conflicts -f "https://github.com/rancher/system-upgrade-controller/releases/download/${SUC_VERSION}/crd.yaml"
kubectl apply --server-side --force-conflicts -f "https://github.com/rancher/system-upgrade-controller/releases/download/${SUC_VERSION}/system-upgrade-controller.yaml"
kubectl label namespace system-upgrade pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite
kubectl -n system-upgrade rollout status deployment/system-upgrade-controller --timeout=180s

# On first install and before any Traefik chart bump, apply the pinned CRDs before srv0-base:
bash scripts/apply-traefik-crds.sh
helm upgrade --install srv0-base targets/srv0/k3s-base -n base --create-namespace -f targets/srv0/k3s-base/values.yaml -f config/srv0/values.yaml --dependency-update --timeout 15m
helm upgrade --install srv0-apps targets/srv0/k3s-apps -n apps --create-namespace -f targets/srv0/k3s-apps/values.yaml -f config/srv0/values.yaml --dependency-update --timeout 15m
helm upgrade --install srv0-edge targets/srv0/k3s-edge -n edge -f targets/srv0/k3s-edge/values.yaml -f config/srv0/values.yaml --timeout 10m
```

The SUC block is idempotent and only needed when `SUC_VERSION` changes; base owns the Plans. `srv0-edge` has no dependencies and omits `--create-namespace` (base creates `edge`). The first base upgrade after a kubectl-applied state needs `--take-ownership`; normal upgrades do not.

### 4.3 Upstream `HelmChart` CRs: asynchronous installs

A release renders ordinary resources *and* `HelmChart` CRs (`apiVersion: helm.cattle.io/v1`) asking K3s's helm-controller to install an upstream chart (`spec.chart`, `repo`, `version`, `targetNamespace`, `valuesContent`, often `failurePolicy: abort`). `helm upgrade srv0-base` returns once outer objects are applied; it does not wait for upstream installs. For each CR the controller runs a `helm-install-<chart>` Job with installer identity `helm-<chart>` ServiceAccount and `helm-<ns>-<chart>` ClusterRoleBinding.

`HelmChart` CRs here:

- `srv0-base`: `authelia`, `cert-manager`, `crowdsec`, `csi-driver-nfs`, `descheduler`, `falco`, `local-apps-provisioner` (OCI), `k8s-monitoring`, `loki`, `prometheus`, `traefik`.
- `srv0-apps`: `app-template` CRs for `opodsync`, `fmd`, `fmd-stats`, `freshrss`; upstream charts `homeassistant`, `immich` (OCI).

Other apps are native manifests in `k3s-apps/templates/` (arr-stack, headlamp, open-webui, Jellyfin, FileBrowser, Frigate, Linkwarden, llama-cpp, logtfy, Mosquitto, Navidrome, Nextcloud, OpenCanary, qBittorrent, Syncthing, hooks) or rendered by the `d4ta` chart dependency. Grafana is native in `k3s-base/templates/monitoring.yaml`; the old `grafana` Helm release has been retired. A CR's `metadata.namespace` can differ from `spec.targetNamespace` (e.g. `traefik` CR in `base`, installs in `edge`).

After a `HelmChart` upgrade, drop stale installer identities (keep completed `helm-install-*` Jobs; deleting one makes the controller recreate the Job/SA/CRB trio):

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

A stale Helm release uninstall once deleted a cluster-scoped binding and silently froze workload metrics. After every base deploy run `kubectl auth can-i --as=system:serviceaccount:platform:k8s-monitoring-kube-state-metrics list pods --all-namespaces` (must print `yes`). Be cautious uninstalling/reinstalling releases to "fix" async state; Helm can delete cluster-scoped objects it tracks.

Traefik CRDs: the upstream chart's `crds/` installs them on first install, but Helm never upgrades CRDs on later upgrades; the repo keeps no CRD copy. `scripts/apply-traefik-crds.sh` ensures `k3s-common` is built, renders `srv0-base` with chart + `config/srv0/values.yaml` and `--show-only templates/traefik.yaml` to read the pinned Traefik chart version, renders that upstream chart with `--include-crds`, extracts only `CustomResourceDefinition`s, and applies them server-side with `--force-conflicts` (errors on missing version/zero CRDs). Run it before a Traefik chart bump — and before the `srv0-base` deploy, since `srv0-base` owns the Traefik `HelmChart` CR. The Traefik `HelmChart` sets `forceConflicts: true` so the chart reconciles field ownership after the out-of-band CRD update.

### 4.4 Verify a `srv0` deploy

From [Operations](../reference/operations.md#verify):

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
kubectl auth can-i --as=system:serviceaccount:platform:k8s-monitoring-kube-state-metrics \
  list pods --all-namespaces
```

Also check `kubectl -n edge get certificate edge-tls` and `kubectl -n edge get ingressroute,middleware`. `get helmcharts` lists CRs, not install health — check install Jobs/pods/Warning events too; validation renders only app-template charts, so upstream chart failures appear here. Never paste `helm get values`/`helm get manifest` or Secret `-o yaml` output (AR-17 values can be included).

---

## 5. Compose targets deploy

Run from the repo root, on the target, with `sudo`:

```bash
# vps0
sudo docker compose --env-file config/vps0/compose.env -f targets/vps0/compose/compose.yaml -f targets/vps0/compose/compose.private.yaml --env-file targets/vps0/compose/.env up -d --remove-orphans
# bigpc
sudo docker compose --env-file config/bigpc/compose.env -f targets/bigpc/compose/compose.yaml --env-file targets/bigpc/compose/.env up -d
# deck
sudo docker compose -f targets/deck/compose/compose.yaml --env-file targets/deck/compose/.env up -d
# pc (no config env)
sudo docker compose -f targets/pc/compose/compose.yaml --env-file targets/pc/compose/.env up -d
# rpi (no config env)
sudo docker compose -f targets/rpi/compose/compose.yaml --env-file targets/rpi/compose/.env up -d
# srv0 public-exposure sidecar
sudo docker compose --env-file config/srv0/compose.env -f targets/srv0/compose/compose.yaml --env-file targets/srv0/compose/.env up -d
```

Repeat the flags for `ps`, `logs -f`, `down`, and `up -d <service>`.
`--remove-orphans` on vps0 removes containers from removed/renamed services.

Config patterns (`targets/vps0/compose/compose.yaml`):

- **Inline `configs:` with `content:`** — `traefik_dynamic`, CrowdSec
  notifications/whitelists, `logtfy_config` live in the committed Compose file
  and use `${VARS}` interpolated from `--env-file` (e.g.
  `${CLOUD_SERVICES_DOMAIN}`, `${CROWDSEC_BOUNCER_KEY}`, `${TARGET}`). Literal
  container `$` is escaped as `$$`. Edit the Compose file to change these.
- **Real `config/` file mounts** — vps0 public-exposure hub conf,
  `config/vps0/authelia/users_database.yml`, `config/vps0/d4ta-agent/agent.json`;
  srv0 sidecar client conf; bigpc agent.json.
- **Committed static files** — `targets/<t>/compose/files/` bind-mounted
  read-only (CrowdSec files, logrotate, Plausible ClickHouse config,
  public-exposure scripts/forwards.conf, rpi go2rtc). Note that Authelia's
  `files/authelia/configuration.base.yml` is **not** bind-mounted; the render
  script reads it on the host and writes the rendered config under
  `$COMPOSE_STATE_DIR/authelia/config/` (below).

vps0 Authelia is assembled by `scripts/render-vps0-authelia.sh` on vps0:
concatenates `targets/vps0/compose/files/authelia/configuration.base.yml` +
rules from `config/vps0/authelia/access_control.yml` + `${...}` values from
`config/vps0/compose.env` into
`$COMPOSE_STATE_DIR/authelia/config/configuration.yml` (`0600`). Run it before
`docker compose up` after changing Authelia rules/env; `--check` verifies the
live file without printing it.

Editing committed Compose or `config/` env values takes effect on the next
`docker compose up -d` (Compose recreates changed containers; add service
names to limit scope). After a Compose deploy that replaced an image, prune
with `sudo docker image prune -af --filter until=336h` (vps0 also runs it
monthly via `targets/vps0/docker-prune`; Kubernetes uses kubelet GC).

---

## 6. Change walkthroughs

| Goal | Edit | Validate | Deploy/verify |
|---|---|---|---|
| Add/change `srv0` app | `k3s-apps/templates/*.yaml` and/or `values.yaml`; template + `config/srv0/values.yaml` for new values/secrets; `EDGE_ROUTES` for hostname | `bash scripts/validate.sh srv0` | unlock; `helm upgrade --install srv0-apps ...`; `srv0-edge` if routes; verify HelmCharts/rollouts |
| Add/change route | `k3s-edge/values.yaml` `EDGE_ROUTES`; middlewares in `edge-middlewares.yaml`/`rate-limits.yaml`; vps0 app labels in vps0 Compose | `validate.sh srv0` (and `vps0` if touched) | `helm upgrade --install srv0-edge ...`; edge-tls reissues; wait Certificate Ready |
| Bump upstream chart / add HelmChart CR | chart template `HelmChart` `spec.version` (and pinned app image tag if needed); `Chart.yaml`/`Chart.lock` for deps; Traefik bump needs CRD helper | `validate.sh srv0` | Traefik: `apply-traefik-crds.sh` before `srv0-base`; deploy owning release; cleanup installer identities; verify |
| Change platform/base resource | `k3s-base/templates/*.yaml`, `values.yaml`, or `files/` (alerting/Falco) | `validate.sh srv0` | `helm upgrade --install srv0-base ...`; verify async HelmCharts/rollouts/events |
| Change Compose app / vps0 dynamic config | `targets/<t>/compose/compose.yaml`/`files/`; new vars in `config_template/compose.env` + `config/<t>/compose.env` | `validate.sh <t>` | exact Compose command for target; prune old images on vps0 |
| Rotate/change secret | `config/<t>/...`; update template too for a new key; vps0 Authelia rules re-render | `validate.sh <t>` | redeploy owning release or `docker compose up -d`; keygen for tunnel keys |
| Add/update app image | committed pin (template/Compose/D4TA values); app repo publishes digest | `check-images.sh` / `validate.sh` | merge Renovate Infra PR after review/validate, then deploy owner |

**srv0 app.** Prefer an official chart or `bjw-s/app-template`; native
manifest only when needed. Add a `HelmChart` CR or manifests in
`k3s-apps/templates/`. Create Secrets in the outer chart from `.Values` keys
(add to `config_template/values.yaml` + `config/srv0/values.yaml`), reference
via `secretKeyRef`; never put secrets in `valuesContent`. Use
`infra.resources` tiers and `infra.local/*` devices only. Keep the pod-security
baseline and add NetworkPolicies (destination ingress policy is the app-to-app
boundary). Pick egress: strict `:3128` (`egress-proxy-env`), broad `:3129`
(`egress-proxy-broad-env`), or direct; label `egress-proxy: "true"` only when
ready to lose direct egress under `EGRESS_PROXY_MODE=enforce`. Pin images
tag+digest; label backup PVCs `auto-backup: "true"`. Add `EDGE_ROUTES` if
exposed. Validate, deploy `srv0-apps` (base first if shared platform changed;
edge if routes changed), verify.

**Route.** `k3s-edge/values.yaml` `EDGE_ROUTES` is the only srv0 hostname
inventory: each `<label>` key becomes `<label>.<SERVICES_DOMAIN>`, generating
`edge-tls` SANs, IngressRoutes, and ExternalName services
`<namespace>-<name>` in `edge`. Set `exposure: public` (websecure +
websecure-proxy) or `private` (websecure only, auto `private-access`
`ipAllowList` for `<LAN_CIDR>` + `10.100.0.0/24`), `service: {name,namespace,
port}` (or `internal: api@internal`), optional path `rules`, `private: true`,
`proxy: true`, `bootstrapPrivate: true`. Define new middlewares in
`edge-middlewares.yaml`/`rate-limits.yaml`. For vps0 apps add labels in
`targets/vps0/compose/compose.yaml`. Choose auth deliberately (Authelia
forward-auth, app-native, or private-only; don't wrap HTTP Basic Auth apps with
Authelia — see Security). Validate and deploy `srv0-edge`; the next edge deploy
reissues the exact-SAN certificate (no wildcards/per-app certs).

**Upstream chart / HelmChart CR.** Edit `spec.version` (and pinned
`image.repository`/`image.tag` for app-version-sensitive charts) in the CR
template; repos are allowlist-enforced. New CRs need `metadata.namespace`,
`spec.targetNamespace`, `failurePolicy: abort`, pinned version, no secrets in
`valuesContent`. For dependency changes run `helm dependency update`, commit
`Chart.lock`, validate. Traefik bumps: `bash scripts/apply-traefik-crds.sh`
before base/edge. Validation renders only app-template CRs, so upstream chart
errors appear after deploy in helm-controller Jobs/pods; run installer cleanup
and verify.

**Platform/base resource.** Edit `k3s-base/templates/*.yaml` or `files/`
(alerting in `files/alerting/`, Falco in `files/falco/`, egress allowlists in
`egress-proxy.yaml`, NetworkPolicies in `namespaces.yaml`/`*-egress.yaml`,
monitoring values in `monitoring.yaml`). Keep `infra.resources` and PSA rules;
new privileged workloads go in `platform`/`apps-privileged`. Validate, deploy
`srv0-base`, verify async HelmCharts/rollouts. After alerting changes check
Grafana provisioning/rule health per Operations; don't edit provisioned rules
in the UI.

**Compose/vps0 dynamic config.** Edit `targets/<t>/compose/compose.yaml` or
`files/`, pin new images, add new vars to `config_template/compose.env` +
`config/<t>/compose.env` (never hand-edit `targets/<t>/compose/.env`). vps0
Traefik dynamic config is the inline `configs.traefik_dynamic.content` block;
service labels define vps0 routers. For Authelia edit
`config/vps0/authelia/`, run `render-vps0-authelia.sh` on vps0, then deploy.
Rerun `prereqs.sh` if you added host bind dirs. Validate and deploy with exact
flags (vps0 includes private overlay and `--remove-orphans`).

**Secret rotation.** Update `config/<t>/...` (template first for new keys).
Validate (key names only). Redeploy the owning release/target. Startup-read
Secrets with checksum annotations (Authelia, ntfy, Linkwarden, Nextcloud) roll
pods; otherwise restart the consumer per template comments; some DB passwords
need an in-app DB update (e.g. Linkwarden `ALTER USER`). Tunnel keys:
`public-exposure-keygen.sh` on srv0 (idempotent; `--force` invalidates every
client profile until confs/values redeploy; copy
`config/vps0/public-exposure/pubexp-server0.conf` to vps0 and redeploy both
sides). VPN profiles: `remote-access-client.sh <client>` on an unlocked host
(writes `config/<hostname>/remote-access/<client>.conf` `0600`, or `--stdout`).
Authelia access-rule edits also need the render script.

**App repo/image.** Add `<owner>/<repo>` to `APP_REPOS` in
`config/srv0/values.yaml` (template counterpart). The CronJob renders
`INFRA_REPO`/`APP_REPOS` into its `renovate-secrets`; on-demand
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
`ghcr.io/blakeblackshear/frigate` (variant-aware GitHub-releases manager);
floating tags (`latest`, `stable`, `release`, `alpine`, bare major,
major+suffix like `3-alpine`, minor-only like `12.4`, llama.cpp channels) are
allowed only for channel-only packages and still need a digest. Channel-only
includes `ghcr.io/<owner>/*` first-party images, LinuxServer, `llama.cpp`,
Bitnami postgres/redis/kubectl, and the script's allowlist; `fedora` and
`jellyfin/jellyfin` may use major tags (still digest-pinned). Chart
`repository`/`tag` values are out of scope for `check-images` (Renovate tracks
them); D4TA's split values are checked by `validate.sh`. The check is
repo-wide and also runs inside `validate.sh`.

### 7.2 Renovate runners

Scheduled runner: `renovate-daily` CronJob in `base`
(`targets/srv0/k3s-base/templates/renovate.yaml`). Six-hourly
(`0 */6 * * *`, `America/Toronto`), `concurrencyPolicy: Forbid`,
`startingDeadlineSeconds: 3600`, `activeDeadlineSeconds: 7200`, one retry;
digest-pinned `renovate/renovate:<version>@sha256:...`; hardened non-root pod;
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
container runs `targets/srv0/k3s-base/files/renovate-run.sh`
(ConfigMap `renovate-scripts`): run Renovate, then best-effort
`renovate-notify.js --since <start>` posts an ntfy summary of fresh/updated
`deps` PRs; notifier failure does not change Renovate's exit code (failed runs
still alert via Grafana job-failed/stale rules). It does not merge or wait; a
manual CronJob can be started with
`kubectl -n base create job --from=cronjob/renovate-daily <name>`.

On-demand: `scripts/renovate.sh [apps|infra|all|clear-cache] [options]`.
`apps`/`infra`/`all` read repo sets from `config/srv0/values.yaml` via
`scripts/repos.sh`; `clear-cache` deletes
`${RENOVATE_CACHE_DIR:-$HOME/.cache/infra-renovate}/renovate` without
credentials. The script exports the overlapping env subset described above
(not identical to the CronJob), derives git author from repo config, uses a
temporary `HOME` (avoids personal git signing) while keeping caches under the
real home, and runs the same Renovate version parsed from `renovate.yaml` via
`npx`. Never print/commit the token.

### 7.3 Shared preset, Infra root config, what is managed

`renovate-preset.json` is extended by app repos via
`github><owner>/Infra//renovate-preset`. It extends `config:recommended`,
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
The `renovate-pr-ops` skill documents the full cross-repo workflow.

Root `renovate.json` (`automerge: false`, Dependency Dashboard, `deps` label,
`extends: ["helpers:pinGitHubActionDigests"]`) adds custom managers for this
repo's formats: K3s image refs (multi-line repository/tag plus separate
digest, single-line `image:`, app-template inline image dicts) under
`k3s-(base|apps)/templates/`; Immich machine-learning and Frigate via GitHub
releases (generic Docker deps disabled to preserve variants); `HelmChart` CR
chart versions for OCI (Docker datasource) and classic `chart:`+`repo:` (Helm
datasource); Plan k3s versions via `k3s-io/k3s` GitHub releases; Traefik
plugin pins in K3s templates and vps0 Compose; Home Assistant integration/card
versions; dotdc and Grafana.com dashboards in the native Grafana provisioning
script; `KATA_VERSION` in `scripts/kata-runtime.sh`; `HELM_VERSION` in
`prereqs.sh`; `SUC_VERSION` in `docs/reference/operations.md`; D4TA images
(`repository`/`tag`/`digest`) in committed `k3s-apps/values.yaml`. Package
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
on each machine; K3s Plan bumps are maintenance-window work after `srv0-base`
deploy and SUC rollout (verify the Plans and chart `HelmChart` CR values
afterward; the repo has no `HelmChartConfig` resources).

---

## 8. Failure modes and gotchas

- **Config key mismatch/rename:** validation reports missing and extra/dead
  keys for `values.yaml` top-level keys and `compose.env`. Rename both template
  and config. Other files only get placeholder checks.
- **Stale chart deps:** editing `Chart.yaml` without `Chart.lock`/rebuilding
  `charts/` can deploy wrong deps. Validate builds when `.tgz` is
  missing/stale; deploy base/apps with `--dependency-update`.
- **Async HelmChart vs outer Helm:** `helm upgrade` success is not rollout
  success. Verify HelmCharts, Jobs/pods, rollout status, `/readyz`, Warning
  events; validation only renders app-template CRs.
- **Order:** SUC controller before base Plans; base → apps → edge; delete
  reverse. Traefik CRDs (`apply-traefik-crds.sh`) before a Traefik bump.
- **Secrets:** never in HelmChart `valuesContent`; outer Secret +
  `secretKeyRef` (`app-template` `secrets` only non-sensitive). AR-17 accepts
  rendered Secret values in the `srv0-base` release Secret; keep base Secret
  read narrow. Authelia JWKS embedding is a known in-tree exception.
- **Stale release uninstall:** don't uninstall/reinstall to fix async state; a
  past uninstall deleted a cluster-scoped binding and froze KSM metrics. Run
  the SA/CRB cleanup loop, keep completed `helm-install-*` Jobs, and check the
  kube-state-metrics `kubectl auth can-i` after every base deploy.
- **Compose env omission:** any `--env-file` disables auto `.env`; pass both
  config and machine facts (facts last), plus vps0's private overlay. Don't
  edit generated `.env`; rerun `prereqs.sh` for bind-dir/UID changes.
  Clean-checkout validation skips Compose rendering.
- **Hostname mismatch warning:** `require_target` only warns so cross-target
  validation works; you are on the wrong host for host-local actions/deploy.
- **Kubeconfig unlock:** keep the session running; Ctrl-C removes ACL/symlink;
  `--lock` after a crash. Never widen permissions or set a permanent
  `KUBECONFIG`; sudo expiry without a terminal makes the watchdog exit.
- **SUC/K3s:** base owns Plans; controller + namespace label first. Bumping
  SUC/Plan is maintenance-window work; re-run `kubeconfig-unlock.sh` after a
  node restart and verify Plans/HelmChart CR values (no `HelmChartConfig`
  resources exist in the repo).
- **Dry-run vs deploy:** `helm template`/`--dry-run`, `docker compose config
  --quiet`, and `validate.sh` are preflight, not runtime proof; avoid printing
  rendered charts/configs from real config (they contain secrets).
- **Accidental breakers:** changing template keys; disallowed chart repo; raw
  resources; privileged workload in base/apps or changed PSA labels; renaming
  `PLATFORM_NAMESPACE`/`APPS_PRIVILEGED_NAMESPACE` without migrating
  PVCs/policies; editing k3s common config (`disable: [traefik]`, flannel,
  kubeconfig mode, encryption); skipping CRD helper on Traefik bump; editing
  `EDGE_ROUTES` without deploying edge (cert SANs stale); hand-editing digests.

---

## 9. Read-only inspection and verification

Avoid commands that dump Secret values or rendered manifests from real config.

```bash
git status --short
bash scripts/check-images.sh
bash scripts/validate.sh <target>   # prints key names only; may build charts/*.tgz
git check-ignore -v config/<target>/values.yaml targets/<target>/compose/.env
```

Do not run raw `helm template` or `docker compose config` without `--quiet`
with real `config/` values unless you intend to handle secret-containing output.

`srv0` (with an unlock session running):

```bash
kubectl get nodes -o wide
kubectl get ns --show-labels
kubectl get helmcharts -A
helm list -A
kubectl -n base get deploy,statefulset,daemonset
kubectl -n apps get deploy,statefulset,daemonset
kubectl get pods -A
kubectl get --raw /readyz
kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | tail -20
kubectl -n edge get certificate edge-tls
kubectl -n edge get ingressroute,middleware
kubectl get networkpolicy -A
kubectl auth can-i --as=system:serviceaccount:platform:k8s-monitoring-kube-state-metrics \
  list pods --all-namespaces
kubectl -n base logs deploy/grafana --since=5m
kubectl -n base logs deploy/egress-proxy --tail=100
```

Use `kubectl get secret -o name` for names only; never `-o yaml`/`json` on
Secrets or `helm get values`/`helm get manifest` on a shared screen.

Compose targets (same flags as deploy; omit config env for deck/pc/rpi, add
`-f compose.private.yaml` for vps0):

```bash
sudo docker compose [flags...] config --quiet    # no value output
sudo docker compose [flags...] ps
sudo docker compose [flags...] logs --tail=100 <service>
sudo docker ps
sudo docker image ls
bash scripts/render-vps0-authelia.sh --check     # on vps0; no config output
```

Prefer logs/`docker ps` over `docker inspect`/raw `docker compose config`,
which can expose environment secrets.

---

## 10. File map

| Concern | Where |
|---|---|
| Targets, request paths, design goals | `docs/README.md` |
| Config/secrets layout, first boot | `docs/deep-dives/deploy-and-config-flow.md` sections 1–2, `AGENTS.md` |
| Validation/preflight/CI | `scripts/validate.sh`, `scripts/check-images.sh`, `.github/workflows/validate.yml` |
| Config init, shared env/readers | `scripts/init-config.sh`, `scripts/common.sh`, `scripts/config.sh`, `scripts/repos.sh` |
| Machine prerequisites/tools | `scripts/prereqs.sh` |
| K3s bootstrap/node config | `scripts/k3s-server.sh`, `k3s-node-prep.sh`, `k3s-join.sh`, `k3s-server-config-common.yaml`, `k3s-audit-policy.yaml` |
| Kubeconfig unlock/lock | `scripts/kubeconfig-unlock.sh` |
| Base chart | `targets/srv0/k3s-base/` |
| Apps chart | `targets/srv0/k3s-apps/` |
| Edge chart (`EDGE_ROUTES`) | `targets/srv0/k3s-edge/` |
| Shared library chart | `targets/srv0/k3s-common/templates/` |
| srv0 config template / Compose sidecar | `targets/srv0/config_template/`, `targets/srv0/compose/` |
| Traefik CRD helper | `scripts/apply-traefik-crds.sh` |
| SUC Plans / K3s pins | `targets/srv0/k3s-base/templates/system-upgrade.yaml`, `docs/reference/operations.md#deploy` |
| Renovate CronJob + wrappers | `targets/srv0/k3s-base/templates/renovate.yaml`, `targets/srv0/k3s-base/files/renovate-run.sh`, `targets/srv0/k3s-base/files/renovate-notify.js` |
| Renovate policy/on-demand | `renovate.json`, `renovate-preset.json`, `scripts/renovate.sh`, `scripts/repos.sh` |
| Compose targets | `targets/{vps0,bigpc,pc,deck,rpi}/` |
| vps0 Authelia renderer | `scripts/render-vps0-authelia.sh`, `targets/vps0/compose/files/authelia/` |
| Public-exposure keys/confs | `scripts/public-exposure-keygen.sh`, `scripts/preboot.sh`, `docs/deep-dives/public-exposure-tunnel.md` |
| Remote-access profiles | `scripts/remote-access-client.sh`, `docs/deep-dives/remote-access-vpn.md` |
| NFS image build / prune | `targets/srv0/k3s-base/nfs-server-src/`, `.github/workflows/nfs-server-image.yml`, `targets/vps0/docker-prune/` |
| Deploy/verify runbook | `docs/reference/operations.md` |
| Topic deep-dives | [Platform](../reference/platform.md), [Security](../reference/security.md), [Apps](../reference/apps.md), [Edge and auth](edge-and-auth.md), [Network policies and egress](network-policies-and-egress.md), [Remote-access VPN](remote-access-vpn.md), [Storage and backups](storage-and-backups.md), [Public-exposure tunnel](public-exposure-tunnel.md) |
