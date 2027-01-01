# Repo, config, and deploy

**Goal of this chapter:** understand how a change in this checkout becomes a
running change on a machine. **Time:** about 6 minutes.

## Repository layout

```text
targets/<TARGET>/     everything specific to one machine
scripts/              shared operational scripts
config/               gitignored real values and secrets
docs/                 this handbook
AGENTS.md             rulebook for automated agents and maintainers
```

There is no build step. Everything a target needs lives under
`targets/<TARGET>/`; deployment config for the single `srv0` Helm release is
copied from `targets/srv0/config_template/` into gitignored `config/srv0/`.

| Target | Committed files |
|---|---|
| `srv0` | `chart/`, `compose/` (public-exposure sidecar), `config_template/`, `k3s/`, `nfs-server/` |
| `vps0` | `compose/` (including `files/`), `config_template/`, `authelia/`, `docker-prune/`, `host-hardening/` |
| `bigpc`, `pc`, `rpi` | `compose/`; `bigpc` also has `config_template/` |

The only built image is the NFS server (`targets/srv0/nfs-server/`), published
by a GitHub workflow. CI validates changes; it does not deploy them.

## Configuration and secrets

Committed `config_template/` files describe the shape and comments for real
values. `scripts/init-config.sh <TARGET>` copies them into gitignored
`config/<TARGET>/`; fill that copy on the target. Existing files are never
overwritten. `scripts/prereqs.sh` creates runtime directories and machine-fact
`.env` files (UID, Docker group, host timezone, state paths), plus the
`infra-compose.service` unit on Compose hosts.

Rules that matter:

- Never commit real values, keys, or generated configs.
- Keep deployment keys in `targets/srv0/config_template/values.yaml`, not in
  `targets/srv0/chart/values.yaml`. Chart values hold only committed structure:
  `edge.routes`, D4TA defaults, and `frigate.model.*`.
- Config keys use nested lowerCamelCase sections (`platform`, `edge`,
  `authelia`, per-app maps); flat UPPER_SNAKE keys are rejected by validation.
- Do not read `config/` casually. If a task needs a section, read only that
  section after explicit user consent (see `AGENTS.md`).
- Secrets belong in Kubernetes Secrets created by the outer chart and mounted
  or referenced via `valueFrom.secretKeyRef`, never in HelmChart
  `valuesContent`. One visible exception exists for Authelia's JWKS key; see
  [decision 0003](../decisions/0003-gitignored-config-and-secrets.md).

See the [glossary](../glossary.md#configuration-and-secrets) for the terms.

## Validation

`bash scripts/validate.sh <TARGET>` (implemented in `scripts/validate.py`) runs
the preflight checks. It verifies:

- config mirrors the template with no placeholders and complete keys;
- chart values ownership and the D4TA ingress contract;
- Compose rendering and config mounts;
- Helm lint/template for the `srv0` chart;
- PSA labels, pod security, resource tiers, image policy, chart allowlist;
- shellcheck/yamllint and documentation links/anchors, explicit repo paths, and
  ADR shape when those tools are installed;
- Kubernetes schema validation with kubeconform when installed (CI).

CI (`.github/workflows/validate.yml`) runs validation for `srv0` and `vps0`,
plus the Renovate config validator, actionlint, and `git diff --check`. Local
validation is useful but optional; validation never prints secret values.

## How `srv0` deploys

`srv0` has one Helm release, `srv0`, in namespace `base`. The chart lives in
`targets/srv0/chart/` and installs many resources, including upstream charts
as `helm.cattle.io/HelmChart` custom resources. K3s's helm-controller installs
those HelmCharts asynchronously, so **`helm upgrade` returning successfully is
only half a deploy**.

The order matters:

1. **Unlock kubeconfig for your user session.** The admin kubeconfig stays
   root-only (`0600`). Run `bash scripts/kubeconfig-unlock.sh` as your normal
   user and leave that terminal running; it grants your user a temporary ACL,
   replaces `~/.kube/config` with a symlink to the K3s kubeconfig, and cleans
   up on Ctrl-C or `--lock`. It is a convenience helper for the target host,
   not a hardened multi-user tool; do not run it over an important personal
   kubeconfig.
2. **Install/update the system-upgrade controller** (first install, or when its
   pinned release changes). Use the official Rancher release manifests and
   label `system-upgrade` privileged; the chart owns the K3s upgrade Plans.
3. **Apply Traefik CRDs** before the first install and before any Traefik chart
   bump: `bash scripts/apply-traefik-crds.sh`.
4. **Deploy:**
   ```bash
   tz="$(timedatectl show -p Timezone --value)"
   helm upgrade --install srv0 targets/srv0/chart -n base --create-namespace \
     -f targets/srv0/chart/values.yaml -f config/srv0/values.yaml \
     --set-string platform.timezone="$tz" --set-string d4ta.timezone="$tz" \
     --dependency-update --timeout 15m
   ```
   The first upgrade after a kubectl-applied state may need
   `--take-ownership`; normal upgrades do not.
5. **Verify** HelmCharts, rollouts across all workload namespaces, pods, `/readyz`,
   and Warning events. Do not stop at step 4.

Exact commands, including Compose targets and the full verification block, are
in [Deploy](../how-to/deploy.md) and [First boot](../how-to/first-boot.md).

## How Compose targets deploy

Each Compose target runs its stack through `infra-compose.service` on the host.
That unit includes the target's Compose file, the gitignored config env where
present, and the generated machine-fact `.env`. After config changes:

```bash
sudo systemctl restart infra-compose.service
sudo systemctl status --no-pager infra-compose.service
```

`vps0` also renders Authelia config from `config/vps0/authelia/` with
`targets/vps0/authelia/render.sh` before restarting. `srv0`'s public-exposure
sidecar is managed directly with Docker Compose.

## Change walkthroughs

| Change | Edit | Validate/deploy |
|---|---|---|
| Add/change an `srv0` app | `targets/srv0/chart/templates/apps/<app>.yaml` or folder; keys in `config_template/values.yaml` and `config/srv0/values.yaml`; hostname in `edge.routes` | `validate.sh srv0`; deploy; verify |
| Change route | `edge.routes` in `targets/srv0/chart/values.yaml`; middleware details in `edge-*.yaml`; vps0 labels in Compose | `validate.sh srv0` (and `vps0`); deploy; wait for certificate |
| Change platform/base resource | `chart/templates/base/<area>/` or `chart/files/` | `validate.sh srv0`; deploy; verify HelmCharts/rollouts |
| Change Compose service | `targets/<TARGET>/compose/`; `config_template/compose.env` if new config | `validate.sh <target>`; restart; verify |
| Update a pinned image/chart | Let Renovate open the PR; review and merge; deploy | CI validation; manual deploy |

## Updates and Renovate

Renovate runs as the scheduled `renovate` CronJob in `base` and opens PRs
for image/chart/tool updates. **Infra PRs are never auto-merged:** review,
merge, then deploy. App repositories auto-merge non-major updates after their
required `test` check; majors wait on the Dependency Dashboard.

Images must be immutable pins with tags/digests; runtime rules live in
`scripts/check-images.sh`. There are documented exceptions (for example
tag-only Immich/Frigate images and the tagless K3s upgrade image). Never
hand-pin an app digest; let Renovate do it. K3s upgrades come from the SUC
Plans; Helm tool updates apply on the next `scripts/prereqs.sh` run.

## Failure modes to remember

- **Async HelmCharts:** outer Helm success does not mean workloads rolled out.
  Check the HelmCharts and their Jobs/pods.
- **Missing config keys:** validation reports mismatches between template and
  filled config; fix both files together.
- **Secrets in the wrong place:** HelmChart `valuesContent` is readable as an
  ordinary resource; use an outer-chart Secret.
- **Stale CRDs:** Helm does not upgrade CRDs on chart upgrades; run the CRD
  helper before a Traefik bump.
- **Do not uninstall/reinstall the release to fix async state**; it can delete
  cluster-scoped resources. Follow the cleanup and verification in the how-to.

### Why it is built this way

- **Local push, no GitOps controller:** fewer moving parts; the cluster does not
  depend on a remote Git service. Because K3s HelmCharts are async, explicit
  verification is part of the workflow rather than assumed success. See
  [decision 0002](../decisions/0002-local-push-deployment.md).
- **Templates in Git, values outside:** avoids a second source of truth and a
  separate encryption/key-management workflow; accepted residual risk is that
  Helm stores rendered Secret values in the release Secret. See
  [decision 0003](../decisions/0003-gitignored-config-and-secrets.md).
- **One `srv0` release:** one chart and one values split replace the earlier
  base/apps/edge release graph; the `edge` namespace remains a security
  boundary, not a separate deploy unit. See [decision 0006](../decisions/0006-edge-namespace-and-namespaced-traefik.md).
- **Manual Infra gate:** updates to this repo can change security boundaries;
  app repos can auto-merge after tests, but infra rollouts stay deliberate. See
  [decision 0016](../decisions/0016-renovate-and-image-policy.md).

---

**Previous:** [Start here](00-start-here.md) · **Next:** [Platform, workloads, and apps](02-platform-workloads-and-apps.md)
