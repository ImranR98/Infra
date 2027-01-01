# First boot

Prepare a machine and create its gitignored config before deploying. Run these
commands from the repo root on the target host (its hostname should match the
target name: `srv0`, `vps0`, `bigpc`, `pc`, `rpi`).

## Host prerequisites

Each machine is bootstrapped at the OS/user level first. Install:

- Docker Engine and the Compose v2 plugin (all Compose targets and the srv0
  public-exposure sidecar);
- packages: `git`, `curl`, `jq`, `yq`, `python3`, PyYAML for `python3`
  (`python3 -c 'import yaml'` must work for `scripts/validate.py` and
  `scripts/kata-runtime.sh`),
  `openssl`, `rsync`, `acl` (`setfacl`), the distro NFS client package
  (`nfs-utils`/`nfs-common`), and `wireguard-tools`;
- optional local validation tools: `shellcheck`, `yamllint`;
- Node.js/`npx` only if you run `scripts/renovate.sh` locally.

You need systemd available and permission to use `sudo` for host setup.

## Prepare the host

`scripts/prereqs.sh` installs/updates the pinned Helm binary, creates runtime
state directories (`compose_live_state`, `k3s_live_state`, app-data), generates
machine facts (`targets/<TARGET>/compose/.env`, including the host timezone)
and bind directories, and installs/enables `infra-compose.service` on Compose
targets.

```bash
bash scripts/prereqs.sh
```

## Create and fill config

Create the gitignored config tree from the committed template. Existing files
are never overwritten.

```bash
# srv0: detect platform.uid from the current user
bash scripts/init-config.sh srv0 --detect

# vps0, bigpc, or another target with a config template: no --detect
bash scripts/init-config.sh <TARGET>
```

Fill `config/<TARGET>/` from the comments in `targets/<TARGET>/config_template/`.
Keep secrets out of Git and avoid broad dumps of `config/`; read only the
section you are editing. For `srv0`, the single deployment file is
`config/srv0/values.yaml`; `config/srv0/compose.env` is for the sidecar. For
`vps0`, render Authelia after filling its config:

```bash
bash targets/vps0/authelia/render.sh
```

For `srv0`, also review the host bootstrap details in
[Platform reference: K3s on srv0](../reference/platform.md#k3s-on-srv0) before
first cluster install if the machine is not already provisioned.

## Validate

```bash
bash scripts/validate.sh <TARGET>
```

`validate.sh` checks config completeness/placeholders, Helm rendering (for
srv0), Compose config, image pins, security/resource rules, shell/YAML style,
and doc links when tools are installed. Schema validation runs when
`kubeconform` is available (CI).

## Next

- `srv0`: set up SUC and deploy with [Deploy and verify](deploy.md).
- Compose targets: restart `infra-compose.service` using [Deploy and
  verify](deploy.md#compose-targets).
- Optional out-of-band access: install preboot/keys using [Update and
  maintain](update-and-maintain.md).
