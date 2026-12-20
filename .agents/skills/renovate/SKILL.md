---
name: renovate
description: Renovate + CI/CD operations for the Infra homelab and its app repos. Use to onboard an app into Renovate/GitHub Actions CI/CD (tests, GHCR publish, deployment digest wiring), review or merge Renovate PRs across any repo (including open-but-unmerged ones), fix a stalled Renovate or image-publish flow, or deploy merged updates to srv0, vps0, pc, bigpc, or rpi.
---

# Renovate + CI/CD

Two modes, one pipeline:

```text
dependency release
  → Renovate (external runner) → app PR
  → app `test` job (required) → auto-merge
  → app `publish` job → GHCR image + digest
  → Infra/ deployment Renovate → digest PR
  → human merge → deploy
```

- **Onboarding (Mode A)** builds the app-side pipeline and optional deployment
  hookup. Details: [references/onboarding.md](references/onboarding.md) and
  [references/infra-hookup.md](references/infra-hookup.md).
- **PR operations (Mode B)** inventories/merges PRs, works the manual Infra
  gate, and deploys on consent. Details:
  [references/pr-ops.md](references/pr-ops.md) (risk tiers, troubleshooting,
  deploy/verify, upgrade-watch).

## Non-negotiables

- Never print, commit, or inspect secret values; never read runtime
  `config/`/state values. Tokens come from existing environment/config helpers.
- Never merge or deploy from onboarding; it opens app PRs and reports.
- Never merge an Infra PR or deploy without explicit user approval via the
  `question` tool (unless the user pre-authorized that exact named batch).
- Never assume an app repo checkout exists. Use the GitHub API; if a temporary
  clone is needed, use `mktemp -d` and remove it afterwards.
- Never pin an app image/digest by hand. Renovate opens the Infra digest PR
  after the app's `publish` promotes the tag.
- Never bypass a failing/required check, branch protection, or a
  `renovate/stability-days` pending status.
- Never enable major auto-merge without a required, meaningful `test` gate.
- Never commit the user's work-in-progress Infra changes; stash and restore.
- Deploy only where this checkout has access (srv0 locally, vps0 over SSH).
  For pc/bigpc/rpi print commands instead.
- Compose deploys clean up old images: `sudo docker image prune -af --filter until=336h`
  after an `up -d` that replaced an image (run it if `sudo -n true`, else print).
- Use the `question` tool for every consent gate (Infra merge, app major/Tier C,
  deploy), batching related decisions with concrete options, recommended first.

## Mode A — Onboarding an app

Required inputs: git URL or local clone; confirm default branch, image
name/tag scheme, registry/visibility, deployment refs, architectures, existing
CI/tests. Never ask for tokens.

Phase summary (full guidance in
[references/onboarding.md](references/onboarding.md)):

0. **Preflight** — clean branch, detect default branch, visibility,
   archived/frozen status, tooling. Stop if no app repo, image built in the
   deployment repo, or archived/frozen.
1. **Survey** — run
   `bash .agents/skills/renovate/scripts/survey-repo.sh <repo>` and inspect
   manifests, lockfiles, Dockerfiles, base images, `ARG` downloads, system
   packages, workflows, pre-commit, tests, registry/deployment refs. Present an
   inventory before large changes.
2. **Test gate** — existing passing tests reused; add minimal meaningful tests
   for critical behavior + production-image build/smoke for major safety.
   Placeholder tests or `--version`-only smoke do not gate majors.
3. **CI + publish** — `.github/workflows/ci.yml` with a required `test` job and
   default-branch-only `publish` job (`needs: test`, GHCR login with
   `GITHUB_TOKEN`, `packages: write`, matching tags + digest, concurrency group).
   Do not reference the deployment repo in app-side files.
4. **Renovate** — app `renovate.json` extends
   `github>ImranR98/Infra//renovate-preset`; add only app-specific rules/custom
   managers for non-standard pins. Validate with
   `renovate-config-validator --strict` and `renovate --platform=local --dry-run=lookup`.
5. **Registry migration (if needed)** — Docker Hub → GHCR; preserve names/tags,
   update all refs; visibility is independent of repo visibility (public
   package preferred for generic images, irreversible flip, verify anonymous
   pull). Never commit credentials.
6. **Deployment hookup (optional)** —
   [references/infra-hookup.md](references/infra-hookup.md): add repo to
   `APP_REPOS` in `config/srv0/values.yaml` (value-blind, never print), update
   every deployment reference, verify the first Renovate run opens the digest PR.
7. **Verify + report** — tests/smoke, validator/lookup, PR `test` green,
   publish tags/digest, deployment refs updated, deviations table, residual
   risk. Do not deploy.

Divergence: ask before weakening the test gate/major policy, changing registry
or consumers, changing runtime behavior, security/irreversible/broad refactors,
or onboarding archived/frozen/no-repo/Infra-built images. Mechanical choices
(test command, CI step order, stack-appropriate Dockerfile) can proceed with a
recorded reason.

Stop and ask for: no/multiple production Dockerfiles; unconfirmed image/tag
scheme; archived/frozen or no app repo; untestable app; risky runtime major;
private/public visibility or consumer impact; unusual deployment auth; secret-
or service-dependent tests; major auto-merge without a sufficient gate.

## Mode B — Cross-repo Renovate operations

Scope: **every Renovate PR** in `INFRA_REPO` and `APP_REPOS`; open-but-unmerged
app PRs are work items too. Infra PRs are the human gate.

### Automation model

- `renovate-daily` CronJob is a pure 6-hourly Renovate run; best-effort ntfy
  summary only.
- App repos extend the shared preset: non-major updates (patch/minor/digest/
  pin/lockfile) auto-merge after required `test`; majors wait on the dashboard.
  No release-age hold (`minimumReleaseAge` removed).
- Infra image refs are pinned by version tag + digest (`:latest@sha` for
  first-party/channel images). Merging an app PR runs app CI `test` → `publish`
  (`:sha-<commit>` verified, `:latest` promoted); the next Renovate run opens
  the Infra digest PR. Infra is never auto-merged.
- On-demand Infra run: `bash scripts/renovate.sh infra`, then re-run
  `list-prs.sh`.
- The only local checkout assumed is Infra.

### Autonomy contract

| Work | App non-major | App major / Tier C | Infra PR | Deploy |
|---|---|---|---|---|
| Research | quick skim | required, evidence | required | required |
| Merge | autonomous when checks green | user consent | user approval | — |
| Deploy | — | — | — | user consent |

App majors, 0.x minors with breaking signals, and DB migrations need consent.
Tier assignment and research recipes: [references/pr-ops.md](references/pr-ops.md).

### Phase 1 — Preflight

- `git status --short`; stash Infra WIP with `git stash push -m "renovate"` and
  restore with `git stash pop` after local Infra updates.
- `hostname` (expect srv0) and `kubectl get nodes`; admin kubeconfig is
  root-only, so the user must have an unlock session running. Inventory/merges
  work without cluster access; only runner health and deploys need it.
- `git fetch origin`; confirm local `master` == `origin/master`.
- Confirm GitHub token availability without printing it. Ask for the vps0 SSH
  target/repo path only when a vps0 deploy is planned.

### Phase 2 — Inventory and runner health

```bash
bash .agents/skills/renovate/scripts/daily-health.sh
bash .agents/skills/renovate/scripts/list-prs.sh --recent 24
```

`daily-health.sh`: 0 healthy/in-progress/recovered, 1 failed/stale/suspended/
missing, 2 cannot determine. Pure Renovate run has no `==> [n/9]`; read
`ERROR:`/`WARN:` and Job status; retry after failure is `RECOVERED`.

`list-prs.sh`: open Renovate PRs across Infra/app repos with checks, recent
merges (default 24h), failed default-branch CI (48h). Identify ready app PRs
(required check success; `validate=success` on config-only), majors needing
consent, red/conflicted/no-`test` PRs, legacy `stability=pending` branches
(leave to Renovate), pending Infra pins, missing-image-update causes, open Infra
PRs, broken CI. Widen with `--recent 48+`. Runner failures:
[references/pr-ops.md](references/pr-ops.md#runner-and-publish-troubleshooting).

### Phase 3 — Triage and research

Classify each open PR by repo/risk. App PRs: ready, major/Tier C, or red/held;
check changelog/releases for breaking changes, config/env renames, DB
migrations. Infra PRs: grouped digests, Helm chart/app versions, k3s Plan bumps,
nfs-server source deps, tooling pins (`HELM_VERSION`). Record app → image
mapping for recent merges awaiting Infra pins. Do not use local app paths;
`list-prs.sh` provides repo/number/head SHA/mergeable/check/stability data.

### Phase 4 — App merge exceptions

Renovate normally merges non-majors itself; handle leftovers:

1. Ready non-major PR not yet merged when required check `success`,
   `stability=success`/`missing`, mergeable, research clean: merge via
   `gh pr merge <n> --repo <repo> --squash --delete-branch` or GitHub API
   `PUT /repos/<repo>/pulls/<n>/merge` `{"merge_method":"squash","sha":"<head-sha>"}`.
   Verify `"merged": true`; 405/409 means conflict/race — leave open, report.
2. Approved major/Tier C: explicit consent + same green checks.
3. Never merge `stability=pending`.
4. Do not wait for publish; record merge SHA and mark Infra pin pending.
5. Config-only repos (`d4ta-config`, `*-config`) publish no image.

### Phase 5 — Infra PRs (human gate)

1. Triage all open Infra Renovate PRs; research charts/apps/k3s/digests.
2. Missing digest PR after a successful publish: `bash scripts/renovate.sh infra`,
   re-run `list-prs.sh`; never edit digests by hand.
3. Validate each proposed batch on the PR ref:
   `bash scripts/validate.sh <target>`.
4. Ask approval with the `question` tool (recommended first, hold options,
   specific picks), wait, then:
   ```bash
   git fetch origin pull/<n>/head:renovate/pr-<n>
   git checkout renovate/pr-<n>
   bash scripts/validate.sh <target>
   git checkout master
   git merge --no-ff -m "Merge pull request #<n> from <owner>/<branch>" \
     -m "<PR title>" renovate/pr-<n>
   git push origin master
   ```
5. `infra-digest-pin` marks rollout-needed pins; merging is inert until deploy.
   `HELM_VERSION` bumps are inert until `bash scripts/prereqs.sh` runs.
6. Restore the Infra stash when local work is done.

### Phase 6 — Deploy (on consent)

Push `master` first so remote checkouts can `git pull`. Present one consolidated
ask with the `question` tool (targets in risk order, exact commands, verification
plan, held items). Follow [references/pr-ops.md](references/pr-ops.md#deploy--verify).

1. **srv0**: `bash scripts/validate.sh srv0`, then raw commands in
   [docs/reference/operations.md](../../../docs/reference/operations.md#deploy):
   SUC controller when pin changes, `apply-traefik-crds.sh` before a Traefik
   bump, then one `helm upgrade --install srv0 targets/srv0/chart -n base ...`;
   cleanup helm-controller installer identities; verify HelmCharts, rollouts,
   pods, `/readyz`, warnings, KSM auth check.
2. **srv0 compose sidecars** that changed (e.g. public-exposure client).
3. **vps0**: over user-supplied SSH target/repo path; render Authelia if rules
   changed; `systemctl restart infra-compose.service` or compose `up -d` for
   changed services; verify; prune old images.
4. **k3s Plan bumps (Tier C)**: deploy `srv0`, follow upgrade-watch playbook.
5. **pc/bigpc/rpi**: print `git pull` + validate + compose + prune commands.
6. Compose image prune on every reachable host that replaced an image.

Tooling pins (`HELM_VERSION`): after merge run `bash scripts/prereqs.sh` on srv0
and vps0 (over SSH if needed); print for pc/bigpc/rpi. Script upgrades mismatched
helm including user-local binary; verify `helm version --short` on each host.

Kata runtime (`KATA_VERSION`): installer pin only; after merge unlock kubectl
(a CRI K3s restart may clear the unlock), run
`bash scripts/kata-runtime.sh install <node>` for every
`katacontainers.io/kata-runtime=true` node, restart microVM Deployments one
bundle at a time, verify RuntimeClass/node label/guest kernel/Ready pods.
Rollback: previous `KATA_VERSION` + same install + restarts.

Derived images: `targets/srv0/nfs-server/**` → `.github/workflows/nfs-server-image.yml`
(PR builds/tests; master builds/verifies/promotes). Merge source bump, wait for
publish, next Renovate run opens nfs digest PR, merge, deploy.

SUC bump: update `SUC_VERSION` in `docs/reference/operations.md`, apply raw SUC
block, wait controller rollout, verify both Plans `Complete=True`.
K3s bump: update both Plans in
`targets/srv0/chart/templates/base/cluster/system-upgrade.yaml`, deploy `srv0`,
follow upgrade-watch, re-unlock kubeconfig after restart.
Other chart/app updates: deploy the single `srv0` release, run installer cleanup
loop after any HelmChart change.

### Phase 7 — Verify and report

Run the verification checklist and dead-pod cleanup from
[references/pr-ops.md](references/pr-ops.md#verification-checklist). Never claim
success from `helm upgrade` output alone.

Report: daily-run verdict/errors; app PRs merged/held + whether Renovate or the
skill merged; published app images + Infra pin status; Infra merged PRs with
old→new digest/targets/approval; deployed targets + verification + prune result;
held PRs/reasons; major updates current→available with safety verdict; pending
commands for unreachable machines; failed CI/PR checks/open Dependabot/OSV
alerts ("none" if clean).

## Helpers

- `scripts/daily-health.sh` — pure Renovate CronJob health.
- `scripts/list-prs.sh [--recent HOURS]` — all-repo PR inventory, recent
  merges, failed default-branch CI; shows each check name, `status`,
  `stability`, `major`.
- `scripts/survey-repo.sh <repo>` — read-only dependency/test/CI inventory for
  onboarding.

Helpers read the repo list from `config/srv0/values.yaml` via
`scripts/repos.sh` (same source as the CronJob) and use the GitHub API; they
never assume an app checkout.

## References

- [references/onboarding.md](references/onboarding.md) — app-side survey, test
  gate, CI/publish, Renovate, GHCR, verification.
- [references/infra-hookup.md](references/infra-hookup.md) — this deployment
  repo's runner, digest managers, refs, branch protection, first run.
- [references/pr-ops.md](references/pr-ops.md) — risk tiers, research recipes,
  couplings, troubleshooting, deploy/verify, upgrade-watch.
