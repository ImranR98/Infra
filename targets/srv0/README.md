# srv0 target

Main K3s server plus the public-exposure Compose sidecar.

| Path | Purpose |
|---|---|
| `config_template/values.yaml` | Deployment config template copied to gitignored `config/srv0/values.yaml`; the single owner of deployment keys for the `srv0` Helm release. Also `config_template/compose.env` for the sidecar. |
| `chart/` | Single Helm chart for the `srv0` release (`base`, `apps`, `edge` resources). `Chart.yaml`/`Chart.lock` pin the Alloy and D4TA dependencies; `charts/` is gitignored. `values.yaml` holds only committed chart structure (`edge.routes`, Alloy subchart overrides, `frigate.model.*`, D4TA defaults). `templates/base/` groups `cluster/`, `network/`, `storage/`, `security/`, `services/`, `observability/`; `templates/apps/` holds one app per file/folder plus `d4ta/`; `templates/edge/` holds `edge-certs`, `edge-middlewares`, `edge-routes`, and `rate-limits`; `templates/_*.tpl` are shared helpers (resources, proxy/NO_PROXY, paths, NetworkPolicy baselines). `files/` holds alerting/Falco configs, scripts, and hook scripts. |
| `k3s/` | Host K3s server config shared by `scripts/k3s-server.sh`/`k3s-join.sh` (server config, audit policy). |
| `compose/` | Public-exposure client sidecar (WireGuard host container + scripts). |
| `nfs-server/` | Docker build context for the NFS server image (published to GHCR, consumed by digest). |
| `assets/` | Local-only, gitignored Frigate ONNX model drop location; build recipe lives in `docs/reference/apps.md#frigate-model`. |

Config values are nested lowerCamelCase sections by owner (`platform`, `edge`,
`authelia`, per-app maps); chart `values.yaml` holds only committed chart
structure, never deployment leaf keys (see `AGENTS.md#layout-conventions`). Deploy
with `helm upgrade --install srv0 targets/srv0/chart -n base --create-namespace -f targets/srv0/chart/values.yaml -f config/srv0/values.yaml --dependency-update`
and validate with `bash scripts/validate.sh srv0`.
