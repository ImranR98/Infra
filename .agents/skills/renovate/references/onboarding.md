# App onboarding reference

Default playbook only; adapt with a reason and record divergences. Never leak
secrets or read runtime config/state. Never merge or deploy. Never hardcode
this deployment repo in app-side files.

## Phase 0 — Preflight

Check repo cleanliness/WIP (stash or ask), default branch/remote, visibility,
archived/frozen status, license, available tooling (git, container engine,
language runtime, `gh`/API, linters), and README/AGENTS/CI conventions. Stop and
ask when there is no Dockerfile or more than one plausible production
Dockerfile, no app repo/image built elsewhere, archived/frozen repo, or
untestable app (GUI/daemon/hardware/external service).

## Phase 1 — Survey

Run `bash .agents/skills/renovate/scripts/survey-repo.sh <repo-path>`, then
inspect manually. Inventory:

- app shape/entry points (static, SSR, API, worker, CLI, pipeline, wrapper,
  desktop, library, monorepo); ports, health endpoints, env/config, persistent
  dirs, external services;
- default branch, deployable image(s), Dockerfile(s), tags/reference locations;
- runtime/version files, package managers, lockfiles, nested manifests;
- base images, digest/tag pins, build-time `ARG` downloads, system packages,
  `curl`/installer scripts, pre-commit/tooling pins;
- GitHub Actions/other CI, test command/framework/skips/prerequisites/flakiness;
- current registry/package visibility and every manual install step;
- deployment references and the tag scheme actually consumed.

Output a short inventory table, gaps, and proposed shape before large changes.
Present divergences before rewriting CI.

## Phase 2 — Test gate

A major may merge only if:

1. `test` runs on every PR and Renovate auto-merge waits for `success` (public
   repos may enforce via protection; private rely on Renovate check result).
2. Install/build/lint/typecheck pass from lockfile.
3. Tests exercise primary behavior, not just construction.
4. Production image builds and passes a smoke test.
5. No silently skipped tests; missing prerequisites fail.
6. Deterministic/hermetic enough for CI.
7. You can explain what a major break looks like and which test catches it.

If missing criteria: add coverage or keep majors manual and say why. Reuse
existing passing tests rather than rewriting them to a template. A `test`
script that exits 1 is not a suite. For thin upstream-binary wrappers without a
meaningful gate, keep majors manual.

App-shape expectations: web app = API/behavior tests + image HTTP smoke; worker/
CLI = command/fixture behavior + image entrypoint smoke; thin wrapper = version/
argument smoke only, majors manual; multi-service/monorepo = test each package,
build production image, exercise integrated path.

## Phase 3 — CI and publish

Default GitHub Actions split in `.github/workflows/ci.yml`:

- `test`: checkout, runtime matching production (e.g. `node-version: lts/*` for
  `node:lts-*`), system/native test packages, install from lockfile (`npm ci`),
  lint/typecheck/build, tests with no-skip enforcement, production image build
  and smoke. Make `test` the required branch-protection check.
- `publish`: only default branch (`push`/manual), `needs: test`, permissions
  `contents: read; packages: write`, concurrency group; GHCR login with
  `GITHUB_TOKEN`; build/push `linux/amd64` (or confirmed arches) with the tags
  the deployment consumes (`latest` plus version tag if needed); record digest
  in summary/artifact; no deploy-repo references.

If the app uses another CI, preserve the same split. If no Dockerfile exists,
add one suited to the stack. Pin actions after the first Renovate run; keep
version comments. Test `paths-ignore`/workflow-only changes publish nothing.

## Phase 4 — Renovate config

App `renovate.json` (or `.github/renovate.json`, not both) extends the shared
preset:

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": ["github>ImranR98/Infra//renovate-preset"],
  "packageRules": []
}
```

Shared preset owns `config:recommended`, digest pinning, action pinning, OSV
alerts, dashboard, lockfile maintenance, non-major grouping and auto-merge
policy. Add local rules only for app-specific constraints/held majors; do not
duplicate preset rules or add unused ecosystem presets.

- Group non-majors per ecosystem; keep majors separate; group known monorepos
  or Docker base digest refreshes only when reviewable.
- Runtime strategy: rolling LTS tag + digest by default (CI uses matching
  selector); explicit major + manual gate when native modules/base OS require
  it, documented. Python/Go/Rust/Java use ecosystem version files aligned with
  CI/Dockerfile.
- Custom managers only for real non-standard pins (Dockerfile `ARG`, build
  script version variable, wrapper tag), narrow regex, preserve affixes, test
  with lookup. Do not ignore nested manifests, pre-commit, `.tool-versions`,
  `.nvmrc`, `mise.toml`; `ignorePaths` only for fixtures/examples/generated.
- Schedules must match the actual runner cadence (6-hourly self-hosted).
  Action digest updates need token `workflow` scope; fix permission, never
  disable action updates to hide it.

Validate/dry-run:

```bash
npx --yes -p renovate renovate-config-validator --strict renovate.json
npx --yes -p renovate renovate --platform=local --dry-run=lookup
```

Check every surveyed surface detected, no unexpected `skipReason`, custom
managers produce expected replacements, Docker bases pinned, dashboard lists
files. Common pitfalls: floating bases, `npm install` in Dockerfiles, unpinned
`curl .../latest`, publishing tags deployment doesn't consume, guessed image
names, multiple production Dockerfiles, repo visibility mistaken for package
visibility.

## Phase 5 — Docker Hub → GHCR (if needed)

Package visibility is independent of repo visibility. Public repo → public
package by default (no pull auth). Private repo → new package defaults private:
prefer public for generic images (one-time, irreversible flip in package
settings UI/API; verify anonymous pull); use private + deployment auth only
when image itself must stay private (K3s `imagePullSecret`, Compose login; never
commit credentials).

Migration: search app + deployment repos for every old ref; preserve names/tag
scheme; update Dockerfiles, READMEs, scripts, Compose/Helm/K8s, CI; add GHCR
login/push, remove Docker Hub login/push; deprecate old repo (do not delete
without consent); verify anonymous pull when public.

## Phase 6 — Deployment hookup

Optional; see [infra-hookup.md](infra-hookup.md). Only when deployed here and
after app-side works: add repo to `APP_REPOS` in `config/srv0/values.yaml`
(value-blind!), update all deployment refs, verify first run opens digest PR.
Skip and document pattern for apps deployed elsewhere.

## Phase 7 — Verify and report

App: `git diff --check`; no secrets/generated/unrelated changes; tests
pass/skip counts + duration; lint/typecheck/build; production image build and
smoke (HTTP/CLI/fixture/tools); validator + local lookup detect every surface;
PR `test` green and required check matches protection. Publish: only default
branch; expected GHCR names/tags/digest; anonymous pull for public or configured
auth for private; old push paths removed; deployment tag preserved. Deployment:
runner sees repo/dashboard, digest PR opens/updates all refs, no old registry
refs remain. Report deviations table (phase/default/deviation/reason/approval/
residual risk), manual steps, residual risk. Do not deploy.

Stop/ask cases: no/multiple production Dockerfiles; unconfirmed image/tag;
archived/frozen/no app repo; untestable app; risky runtime major; registry
visibility/consumer impact; multiple/unusual deployment refs; tests needing
credentials/live services/broad refactor; major auto-merge without sufficient
gate. Never claim verification you did not run.
