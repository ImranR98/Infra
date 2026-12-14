# Configuration and secrets

The repo is self-contained except for `config/`, which is gitignored and holds
every real value.

## Layout

```text
targets/<t>/config_template/     committed templates + comments
config/<t>/                      gitignored, filled values
targets/<t>/compose/.env         generated machine facts (gitignored)
```

`scripts/init-config.sh <target> [--detect]` copies the template tree without
overwriting existing files. On `srv0`, `--detect` sets `MY_UID`; accelerator/HA
hardware is fixed in the charts.

## Per-target config

| Target | Files | Consumed by |
|---|---|---|
| `srv0` | `values.yaml`, `compose.env`, `public-exposure/`, `remote-access/` | the three Helm releases (`base`, `apps`, `edge`); public-exposure Compose sidecar; preboot |
| `vps0` | `compose.env`, `authelia/`, `public-exposure/` | Compose; rendered Authelia config |
| `bigpc` | `compose.env` | Compose |
| `pc` | none | machine-fact `.env` only |
| `deck` | none | machine-fact `.env` only |
| `rpi` | none | machine-fact `.env` only |

`srv0`'s `values.yaml` is passed to `srv0-base`, `srv0-apps` and `srv0-edge`
(`-f targets/.../values.yaml -f config/srv0/values.yaml`). `compose.env` is
passed to the srv0 Compose sidecar with `--env-file`. The same `values.yaml`
supplies the Renovate token and Docker Hub credentials for the CronJob and local
`renovate.sh`.

## Machine facts

`scripts/prereqs.sh` / `scripts/common.sh` write `targets/<t>/compose/.env`
(mode 0600) with:

- `MY_UID`, `DOCKER_GID`, `MY_USERNAME`
- `INFRA_STATE_DIR`, `STATE_ROOT`, `COMPOSE_STATE_DIR`, `K3S_STATE_DIR`

Compose always needs this file. Passing any `--env-file` disables Compose's
automatic `.env` discovery, so pass it explicitly. `COMPOSE_PROFILES` also lives
here.

## Secret rules

- `config/`, `targets/*/compose/compose.private.yaml`, and
  `targets/*/compose/.env` are gitignored.
- No encryption step: values are final YAML/dotenv. Use block scalars for
  multiline PEM/JWKS values.
- Keep secrets out of chart templates and command lines. The validator prints key
  names, never values.
- Never put secret values in HelmChart `valuesContent`; HelmChart CRs are
  readable as ordinary resources. Create a Secret in the outer chart and use
  `valueFrom.secretKeyRef`. app-template `secrets` values are for non-sensitive
  chart data only.
- The public-exposure keys and configs are real files under
  `config/<t>/public-exposure/`; never commit them.

## Validation

`bash scripts/validate.sh <target>` checks:

- every template has a filled counterpart with no placeholders;
- key completeness for `values.yaml` and `compose.env`;
- compose mount targets and, where the machine-fact `.env` exists, a compose
  render;
- Helm lint/render, `<no value>` rejection, chart repo allowlist;
- PSA namespace labels, app pod-security baseline, and the resource-tier rule;
- image pinning; shellcheck and yamllint when installed.

When `kubeconform` is installed (CI does this), rendered manifests are also
schema-validated. Run it before every deploy; `scripts/check-images.sh` is also
available standalone.

## Adding a target

Create `targets/<name>/` with a `compose/` directory and, if it has secrets, a
`config_template/`. Add the machine to the target table in
[Architecture](architecture.md#targets), run `init-config.sh <name>`, fill
`config/<name>/`, then run `validate.sh <name>`.
