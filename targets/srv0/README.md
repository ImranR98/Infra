# srv0 target

Main K3s server plus the public-exposure Compose sidecar. See
[docs/guide/02-platform-workloads-and-apps.md](../../docs/guide/02-platform-workloads-and-apps.md)
and [docs/reference/platform.md](../../docs/reference/platform.md) for the full
contracts; this file is only a local file map.

| Path | Purpose |
|---|---|
| `config_template/values.yaml` | Deployment config template copied to gitignored `config/srv0/values.yaml`; also `config_template/compose.env` for the sidecar |
| `chart/` | Single Helm chart for the `srv0` release (`base`, `apps`, `edge` resources) |
| `k3s/` | Host K3s server config and audit policy |
| `compose/` | Public-exposure client sidecar (WireGuard host container + scripts) |
| `nfs-server/` | Docker build context for the NFS server image |
| `assets/` | Local-only, gitignored Frigate model drop location |

Config values are nested lowerCamelCase sections by owner (`platform`, `edge`,
`authelia`, per-app maps); chart `values.yaml` holds only committed chart structure
(see `AGENTS.md#layout-conventions`). Deploy commands are in
[docs/how-to/deploy.md](../../docs/how-to/deploy.md); validate with
`bash scripts/validate.sh srv0`.
