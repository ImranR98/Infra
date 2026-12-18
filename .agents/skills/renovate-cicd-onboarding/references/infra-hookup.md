# Deployment hookup (this Infra)

Skip this phase for apps deployed elsewhere. The app-side pipeline is complete
without it. This reference is the only environment-specific part of the skill.

`docs/` and `AGENTS.md` are the source of truth for the Infra repo's layout,
deploy commands, and safety rules. Read `docs/README.md`,
`docs/reference/operations.md`, and `AGENTS.md` first.

## Runner

The self-hosted Renovate runner has one repository-list source:

- `targets/srv0/k3s-base/templates/renovate.yaml` — the six-hourly CronJob. It
  renders `RENOVATE_REPOSITORIES` from `INFRA_REPO`/`APP_REPOS`; the post-run
  notifier reads the same environment variable.
- `scripts/renovate.sh` — the local/on-demand runner. It sources
  `scripts/repos.sh`, which reads the same values file.

Add the app repo (`<owner>/<repo>`) to `APP_REPOS` in
`config/srv0/values.yaml` (template:
`targets/srv0/config_template/values.yaml`). Do not edit `renovate.yaml` or
`renovate.sh` per app.

The token and Docker Hub credentials are in the same
`config/srv0/values.yaml` (gitignored). `scripts/repos.sh` loads them as
`RENOVATE_GITHUB_TOKEN`, `DOCKERHUB_USER`, and `DOCKERHUB_TOKEN`; the runner
exports the GitHub token as `RENOVATE_TOKEN`. Never print them.

Required token scopes:

- `repo` — read/write repository and PRs.
- `workflow` — push `.github/workflows` changes (action pins/updates). Without
  this, Renovate logs `Workflows update rejection` and action updates abort.
- `read:packages` — only needed if Renovate must read private package metadata;
  a public GHCR package needs no `read:packages` even when its source repo is
  private.

If the runner's image or schedule changes, the repository list needs no sync: it
lives only in `config/srv0/values.yaml`.

## Deployment digest rule

`renovate.json` at the Infra repo root tracks deployment images with custom
regex managers rather than Renovate's built-in `kubernetes` manager. The built-in
manager is intentionally not scoped here because it also extracts Deployment and
NetworkPolicy API versions and duplicate image dependencies.

The custom managers cover:

- `targets/srv0/k3s-(base|apps)/templates/*.yaml` image refs (multi-line
  `repository`/`tag` with optional separate `digest`, single-line `image:` refs,
  and app-template inline image dicts);
- Immich machine-learning and Frigate variant-aware releases (the generic Docker
  dependency is disabled for those packages);
- HelmChart CR chart versions (OCI via the Docker datasource, classic via Helm),
  Plan K3s versions, Traefik plugin pins, Home Assistant integration/card
  versions, dotdc/Grafana.com dashboards, `HELM_VERSION` in `scripts/prereqs.sh`,
  `KATA_VERSION` in `scripts/kata-runtime.sh`, D4TA images in committed
  `k3s-apps/values.yaml`, and `SUC_VERSION` in `docs/reference/operations.md`.

Package rules group all Docker digest/pinDigest updates into `docker digests`
(this currently includes first-party `ghcr.io/imranr98/*` images; there is no
separate `app image digests` rule), isolate `nfs source deps`, pin floating tags,
disable majors for postgres/clickhouse/fedora/helm, override the Authelia image
to `ghcr.io/authelia/authelia`, and label digest updates `infra-digest-pin`.
Headlamp and Seerr are native manifests that already reference full GHCR image
names, so they need no registry-override package rule.

The Infra repo's `automerge` is `false`; do not change that policy without
consent. Image digest pins get the `infra-digest-pin` label, and every Infra PR
is handled by the `renovate-pr-ops` skill with user approval. App non-major
Renovate PRs auto-merge after `test`; majors wait on the Dependency Dashboard.

## Deployment references

Find every reference and update it:

- `targets/vps0/compose/compose.yaml` — Compose images on vps0.
- `targets/srv0/k3s-apps/templates/*.yaml` — K3s workloads.
- `targets/bigpc/compose/compose.yaml`, `targets/pc/compose/compose.yaml`,
  `targets/rpi/compose/compose.yaml` — if the app is deployed there.
- docs/runbooks that pin the image or document a manual build.

Search for the old registry/namespace/image and for `image:`. Update all
production refs. Do not touch a deliberately frozen/disabled image unless the
user asks.

Public package → no pull work, regardless of repo visibility. A private repo
can publish a public package; flip it once in the package settings UI and
verify anonymous pull.

Private package → add the deployment's registry auth. K3s uses an
`imagePullSecret`; Compose uses registry login on the host. Never commit
credentials. Only choose this when the image itself must stay private.

## Branch protection and auto-merge

The app repo's Renovate auto-merge depends on GitHub settings, not just the
config file:

- `allow_auto_merge: true`.
- Required status check: the CI job name (prefer `test`).
- `delete_branch_on_merge` optional.
- Choose whether to require branches to be up to date (strict):
  - strict is safer but multiple open Renovate PRs can wait for a rebase; the
    scheduled runner will eventually rebase them;
  - non-strict lets independent PRs merge after their own test, with the
    post-merge CI on the default branch as the final gate.

Do not enable major auto-merge unless the app's `test` check is required and the
gate is sufficient. If the CI job is not named `test`, either rename it or set
Renovate's `statusCheckNames` to match.

`gh` may not be installed. Use the GitHub UI or the API with the existing token;
never echo the token. Example API shape:

```text
PATCH /repos/<owner>/<repo>            {"allow_auto_merge":true,"delete_branch_on_merge":true}
PUT   /repos/<owner>/<repo>/branches/<branch>/protection   (required status check: test)
```

## First run

After the app repo's CI and `renovate.json` are merged:

- Trigger a one-off run:

  ```bash
  kubectl -n base create job --from=cronjob/renovate "renovate-manual-$(date +%s)"
  ```

  The admin kubeconfig is root-only; run `bash scripts/kubeconfig-unlock.sh` in
  another terminal if needed. Alternatively run `bash scripts/renovate.sh`
  locally.

- Wait for completion and inspect the logs for:

  - `Repository started (repository=<owner>/<repo>)`
  - `Dependency extraction complete`
  - PRs for the expected dependency surfaces
  - no `Workflows update rejection`

- Expect a Dependency Dashboard issue and initial pin PRs (actions, Docker
  bases). Let their `test` job pass before merging.
- After a publish, the deployment-side image digest rule should open/refresh the
  Infra digest PR. Confirm the templates now pin the new digest.

Do not deploy from this skill. Use the normal Infra review/deploy flow; for this
repo that is the `renovate-pr-ops` skill and `docs/reference/operations.md`/`validate.sh`.

## Skip / ask cases

- **No app repo / image built in this deployment repo:** use the deployment
  repo's build/Renovate process; don't onboard app-side.
- **Archived/frozen app:** ask whether it is still used; do not add a new noisy
  pipeline.
- **Not deployed here:** skip this phase; document the deployment-repo pattern.
- **Stale Docker Hub image after a prior GHCR migration:** deprecate, don't
  re-onboard.
- **Private package:** confirm pull auth, or make the package public and verify
  anonymous pull, before adding the digest rule. A private source repo alone
  does not require a private package.
- **Multiple deployment refs:** update all (Compose + K3s + docs); verify none
  remain.
- **Non-`latest` deployment tag:** ensure the app publish workflow produces that
  tag; the digest rule needs the tag that is actually deployed.
- **Digest grouping:** first-party `ghcr.io/imranr98/*` images always join the
  shared `app image digests` group; third-party images stay in `docker digests`.

## Verification

- Infra `git grep` finds no unintended old registry refs for the app.
- The app repo is in `APP_REPOS` in `config/srv0/values.yaml` (read by `scripts/repos.sh`), which feeds `RENOVATE_REPOSITORIES` and the notifier.
- The dependency dashboard exists and lists the expected files.
- A test dependency bump opens a PR, runs the app `test`, and auto-merges only
  when allowed.
- A publish produces a new digest; the Infra PR updates all deployment refs.
- The deployment pulls from GHCR successfully (public anonymously; private with
  the configured auth).
