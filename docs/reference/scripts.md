# Scripts reference

Shared scripts live in `scripts/`. Run them from the repository root unless
noted; use `bash scripts/<name>.sh` (or `sudo` where the page says so).

| Script | Where | Purpose |
|---|---|---|
| `prereqs.sh` | any machine | Install/update pinned Helm, create state dirs/machine facts/bind dirs, install/enable `infra-compose.service` on Compose targets |
| `init-config.sh <target> [--detect]` | any machine | Copy `config_template/` into gitignored `config/` without overwriting; `--detect` sets srv0 `platform.uid` |
| `validate.sh <target>` | any machine/CI | Validate config completeness, Helm render/lint, Compose config, security/resource/image rules, shell/YAML style, docs links/anchors, explicit repo paths, and ADR shape |
| `check-images.sh` | any machine | Enforce image pinning policy (digests/exceptions) |
| `kubeconfig-unlock.sh [--lock]` | srv0 | Temporarily grant user ACL + `~/.kube/config` symlink; Ctrl-C/`--lock` cleans up; replaces existing `~/.kube/config` while active |
| `k3s-server.sh` | srv0 (root) | Bootstrap control plane: prep, official K3s installer, server config, audit policy, labels, Kata |
| `k3s-join.sh` | control plane | Stream prep/installer over SSH to join a server/agent, label it, install Kata by default |
| `k3s-node-prep.sh` | node (root) | Sysctls, kernel tuning, firewall ports/trusted CIDRs; called by K3s scripts |
| `kata-runtime.sh install\|uninstall <node>` | srv0 with kubectl | Install/uninstall pinned Kata microVM runtime via privileged one-shot Jobs |
| `apply-traefik-crds.sh` | any machine with Helm | Render pinned Traefik chart CRDs and apply server-side before install/bump |
| `apply-observability-crds.sh` | any machine with Helm/kubectl | Apply pinned Prometheus Operator and Alloy Operator CRDs server-side before install/bump |
| `egress-report.sh [since]` | any machine with kubectl | Map Squid client IPs to app pods (apps + apps-privileged) and domains; default 24h |
| `opencode-grafana-token.sh` | any machine with kubectl | Create/update a Grafana Viewer-role service account token Secret for the OpenCode sandbox |
| `state-restore.sh` | srv0 | `list`, `restore`, `db`, `compose` snapshots; staged by default, `--live` replaces |
| `update-node-ip.sh [--ip]` | srv0 | Update node IP in K3s config, etcd peer URLs, flannel annotation, wait for cluster |
| `preboot.sh public-exposure\|crypt-ssh` | srv0 | Install initramfs LUKS-unlock module (tunnel preboot or LAN dropbear) |
| `public-exposure-keygen.sh [--force]` | srv0 | Generate tunnel keys/configs; `--force` rotates every peer key |
| `remote-access-client.sh <client> [out\|--stdout]` | unlocked host | Fetch AmneziaWG client profile from pod PVC; no content validation; default writes mode 0600 under gitignored config |
| `renovate.sh infra\|apps\|all\|clear-cache` | any machine | On-demand Renovate run for selected repos (uses gitignored token config) |
| `repos.sh` | sourced | Shared repo lists/local Renovate credentials helpers |
| `common.sh` | sourced | Shared environment helpers and config readers |
| `targets/vps0/authelia/render.sh` | any machine | Render vps0 Authelia config from gitignored config templates |

Validation is implemented in `scripts/validate.py`, invoked through
`scripts/validate.sh`. Operational workflows are in the
[how-to index](../how-to/README.md).
