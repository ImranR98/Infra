# Deployment hookup (this Infra)

Only environment-specific onboarding reference. Read `docs/README.md`,
`docs/reference/operations.md`, and `AGENTS.md` first; they are authoritative
for layout/deploy/safety rules. Never read or print secrets from `config/`.

## Runner

One repository-list source:

- `targets/srv0/chart/templates/base/services/renovate.yaml` — 6-hourly
  `renovate-daily` CronJob; renders `RENOVATE_REPOSITORIES` from
  `INFRA_REPO`/`APP_REPOS`; notifier reads the same env.
- `scripts/renovate.sh` — local/on-demand runner sourcing `scripts/repos.sh`
  (same values file).

Add an app repo (`<owner>/<repo>`) to `APP_REPOS` in `config/srv0/values.yaml`
(template: `targets/srv0/config_template/values.yaml`) value-blind; do not edit
`renovate.yaml`/`renovate.sh` per app. Token and Docker Hub credentials live in
the same gitignored file; `scripts/repos.sh` loads
`RENOVATE_GITHUB_TOKEN`, `DOCKERHUB_USER`, `DOCKERHUB_TOKEN`; runner exports
`RENOVATE_TOKEN`. Never print them.

Token scopes: `repo` (read/write repo/PRs); `workflow` (action pin updates, else
`Workflows update rejection`); `read:packages` only for private package
metadata (public GHCR needs none). Runner image/schedule changes need no repo-
list sync.

## Deployment digest manager

Root `renovate.json` (Infra) uses custom regex managers, not built-in
`kubernetes` (which extracts API versions/duplicate deps). Managers cover:

- `targets/srv0/chart/templates/**/*.yaml` image refs: multi-line
  `repository`/`tag` (+ optional separate `digest:`), single-line `image:` lines
  (`@sha256` captured so pinned refs refresh properly);
- Immich machine-learning and Frigate variant-aware releases (generic Docker
  dep disabled for them);
- HelmChart CR chart versions (OCI via Docker datasource, classic via Helm);
- Plan k3s versions, Traefik plugin pins (K3s + vps0 Compose), Home Assistant
  card/integration pins, dotdc/Grafana.com dashboards in the Grafana download
  script, `HELM_VERSION` in `scripts/prereqs.sh`, `KATA_VERSION` in
  `scripts/kata-runtime.sh`, D4TA images in `targets/srv0/chart/values.yaml`,
  `SUC_VERSION` in `docs/reference/operations.md`.

Package rules group Docker digest/pinDigest updates into `docker digests` (no
separate app-image group), isolate nfs source deps, pin floating tags, disable
majors for postgres/clickhouse/fedora/helm, registry overrides for
Authelia/Headlamp/Seerr, Immich Postgres tag shape, Immich server via GitHub
releases, and label digest updates `infra-digest-pin`.

Infra `automerge` is `false`; never change without consent. Infra PRs are the
human gate (`renovate` skill). App non-majors auto-merge after `test`; majors
are dashboard-gated.

## Deployment references

Update every reference and search old registry/namespace/image + `image:`:

- `targets/vps0/compose/compose.yaml` (and split includes) — vps0 images.
- `targets/srv0/chart/templates/apps/**/*.yaml` — K3s apps, including
  `d4ta/` and `immich/` folders; `targets/srv0/chart/values.yaml` for D4TA
  image digests/HelmChart values.
- `targets/{bigpc,pc,rpi}/compose/compose.yaml` — if deployed there.
- docs/runbooks pinning a manual build/image.

Do not touch deliberately frozen/disabled images unless asked. Public package →
no pull work regardless of source visibility. Private package → deployment
registry auth (K3s `imagePullSecret`; Compose login); never commit credentials.

## Branch protection and auto-merge

Auto-merge depends on GitHub settings too: `allow_auto_merge: true`, required
status check = CI job name (prefer `test`), optional `delete_branch_on_merge`;
strict up-to-date optional (safer but Renovate PRs wait for rebase). Do not
enable major auto-merge unless the app `test` check is required and sufficient.
If CI job name differs, rename or set Renovate `statusCheckNames`.

Use GitHub UI/API with existing token (never echo it). Shapes:
`PATCH /repos/<owner>/<repo>` `{"allow_auto_merge":true,"delete_branch_on_merge":true}`;
`PUT /repos/<owner>/<repo>/branches/<branch>/protection` (required status check).

## First run

After app CI + `renovate.json` merge:

```bash
kubectl -n base create job --from=cronjob/renovate-daily "renovate-manual-$(date +%s)"
# or locally:
bash scripts/renovate.sh
```

Unlock kubeconfig if needed. Verify logs show `Repository started`,
`Dependency extraction complete`, expected PRs, and no workflow rejection.
Expect Dependency Dashboard + initial pin PRs; let `test` pass. After a publish,
the deployment-side manager opens/refreshes the Infra digest PR updating all
refs. Do not deploy from onboarding; use normal Infra review/deploy (`renovate`
skill, `docs/reference/operations.md`, `validate.sh`).

Skip/ask: no app repo/image built here; archived/frozen; deployed elsewhere
(skip hookup, document pattern); stale Docker Hub image after migration; private
package pull auth/visibility; multiple deployment refs; non-`latest` deployment
tag not published; grouping conflicts.

Verify: no old registry refs in Infra; repo in `APP_REPOS`; dashboard exists;
test bump opens PR + auto-merges only when allowed; publish produces digest and
Infra PR updates all refs; deployment pulls GHCR (anonymous/private auth).
