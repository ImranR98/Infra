---
name: renovate
description: Renovate + CI/CD operations for the Infra homelab and its app repos. Use to onboard an app into Renovate/GitHub Actions CI/CD (tests, GHCR publish, deployment digest wiring), review or merge Renovate PRs across any repo (including open-but-unmerged ones), fix a stalled Renovate or image-publish flow, or deploy merged updates to srv0, vps0, pc, bigpc, or rpi.
---

# Renovate + CI/CD

```text
dependency release → Renovate app PR → app test → auto-merge
  → app publish → GHCR tag/digest → Infra digest PR → human merge → deploy
```

- **Onboarding (Mode A):** app CI/publish, Renovate config, optional deployment
  hookup. Details: [onboarding](references/onboarding.md),
  [infra-hookup](references/infra-hookup.md).
- **PR operations (Mode B):** inventory/merge/validate, human Infra gate,
  deploy on consent when the agent has target access, otherwise complete the
  accessible work and hand off manual deploy steps. Details:
  [pr-ops](references/pr-ops.md).

## Non-negotiables

- Never print, commit, or inspect secret values; never read runtime
  `config/`/state values. Tokens come from existing environment/config helpers.
- Never merge or deploy from onboarding.
- Never merge an Infra PR or deploy without explicit user approval via the
  `question` tool (unless that exact named batch was pre-authorized).
- Never assume an app checkout exists; use the GitHub API or a temporary clone.
- Never hand-pin an app image/digest; Renovate opens Infra digest PRs.
- Never bypass failing/required checks, branch protection, or
  `renovate/stability-days`; never enable major auto-merge without a required,
  meaningful `test` gate.
- Never commit the user's WIP Infra changes; stash and restore.
- Deploy only when you actually have the ability/access to do so for that
  target (srv0 cluster access via the unlocked kubeconfig, SSH access to vps0,
  or local/sudo Compose access on pc/bigpc/rpi) and the user approved the
  deploy. If you lack access or permissions, do not try to obtain or bypass
  them: complete all work you can (merges, validation, PR updates), then
  present your findings plus the exact manual deployment commands and
  verification steps the user still needs to run. Never claim a target was
  deployed or verified if you could not access it.
- For routine Compose updates, apply with the target's direct
  `sudo docker compose ... up -d <changed-service>` command (using the flags
  embedded in `infra-compose.service`), not `systemctl restart
  infra-compose.service`; use systemd only when the unit, env/overlay,
  machine-facts/prereqs changed, or a full-stack restart is explicitly needed.
  Print the same direct apply commands for targets you cannot access.
- Always mention the Compose cleanup step `sudo docker image prune -af --filter
  until=336h` whenever an update replaces an image, including in printed
  pending commands for pc/bigpc/rpi; run it where access exists when
  `sudo -n true`, otherwise print it.

## Mode A — Onboarding an app

Inputs: git URL/local clone, default branch, image/tag scheme, registry
visibility, deployment refs, architectures, existing CI/tests. Ask for tokens
never.

Follow [onboarding.md](references/onboarding.md): preflight (clean branch,
visibility, archived/frozen, tooling) → survey
(`bash .agents/skills/renovate/scripts/survey-repo.sh <repo>`) → required
`test` gate + production-image smoke → CI `test`/`publish` workflow → app
`renovate.json` extending `github>ImranR98/Infra//renovate-preset` → optional
Docker Hub→GHCR migration → optional deployment hookup
([infra-hookup.md](references/infra-hookup.md)) → verify and report.

Stop/ask for missing/multiple production Dockerfiles, unconfirmed tags,
archived/no-repo/Infra-built images, untestable apps, risky majors, registry
visibility/consumer impact, unusual deployment auth, secret/live-service tests,
or major auto-merge without a sufficient gate. [onboarding.md](references/onboarding.md)
and [infra-hookup.md](references/infra-hookup.md) are authoritative for details.

## Mode B — Cross-repo Renovate operations

Scope every Renovate PR in `INFRA_REPO` and `APP_REPOS`; Infra PRs are the human
gate. Automation: the 6-hourly `renovate` CronJob runs Renovate and posts a
best-effort ntfy summary; app non-majors auto-merge after required `test`,
majors wait on the dashboard; Infra is never auto-merged. On-demand Infra run:
`bash scripts/renovate.sh infra`.

| Work | App non-major | App major / Tier C | Infra PR | Deploy |
|---|---|---|---|---|
| Research | quick skim | required, evidence | required | required |
| Merge | autonomous when checks green | user consent | user approval | — |
| Deploy | — | — | — | user consent + access; else hand off manual steps |

Tier assignments/research recipes: [pr-ops.md](references/pr-ops.md).

### Workflow

1. **Preflight** — stash Infra WIP; confirm kubeconfig unlock only if cluster
   access is needed; fetch `origin`, confirm `master == origin/master`; confirm
   GitHub token availability without printing it (`GITHUB_TOKEN`,
   `RENOVATE_GITHUB_TOKEN`, or `GH_TOKEN`; helpers fall back in that order).
   Repo lists normally come from `config/srv0/values.yaml`; if that file is not
   available, pass `INFRA_REPO` and `APP_REPOS` via the environment.
2. **Inventory/runner health**
   ```bash
   bash .agents/skills/renovate/scripts/health.sh
   bash .agents/skills/renovate/scripts/list-prs.sh --recent 24
   ```
   `health.sh`: 0 healthy/in-progress/recovered, 1 failed/stale/suspended/
   missing, 2 cannot determine. `list-prs.sh` shows PR/check/stability/major
   state, recent merges, and failed default-branch CI.
3. **Triage/research** — classify open PRs by risk; read changelogs/releases for
   breaking config/env/DB changes. Do not use local app paths.
4. **App merges** — merge ready non-majors only when required check `success`,
   stability not pending, mergeable, research clean:
   `gh pr merge <n> --repo <repo> --squash --delete-branch` (or API with
   `head-sha`). Approved majors/Tier C: explicit consent + same checks. Record
   merge SHA and pending Infra pin; config-only repos publish no image.
5. **Infra PRs (human gate)** — research batches and validate on the PR ref
   with `bash scripts/validate.sh <target>`. Ask approval via `question`, then
   fetch/checkout/validate/merge with `--no-ff` and push `master`. `HELM_VERSION`
   is inert until `prereqs.sh` runs. Never edit digests by hand; trigger
   `scripts/renovate.sh infra` for a missing digest PR.
6. **Deploy only on consent and only if capable** — push `master` first.
   Check which targets you actually have access to (srv0 kubeconfig/cluster
   access, vps0 SSH, local Compose/sudo) and present one consolidated ask with
   exact commands/verification. Where access exists and the user consents,
   follow [deploy & verify](references/pr-ops.md#deploy--verify) and
   [docs/how-to/deploy.md](../../../docs/how-to/deploy.md). srv0: validate,
   apply Traefik CRDs only before a Traefik bump, Helm upgrade, cleanup
   helm-controller installer identities, verify HelmCharts/rollouts/pods/
   `/readyz`/warnings. vps0: pull/validate, render Authelia if rules changed,
   apply changed services with the direct `docker compose ... up -d <services>`
   command using unit flags (restart `infra-compose.service` only if the unit,
   env/overlay, or prereqs changed), verify, prune. pc/bigpc/rpi: if you have
   local access and consent, run the direct Compose apply command for changed
   services plus the image-prune cleanup; if not, print both commands. If you
   lack access or permissions for any target, do not attempt workarounds or
   privilege escalation: stop deploying, and include the unrun apply,
   verification, and cleanup commands in your handoff report. Kata/SUC/K3s/
   nfs-server special steps are in [pr-ops.md](references/pr-ops.md) and
   [docs/how-to/update-and-maintain.md](../../../docs/how-to/update-and-maintain.md).
7. **Verify/report** — verify from cluster/host state only for targets you
   actually deployed, never from `helm upgrade` output alone. Report runner
   verdict/errors, merges and approvals, Infra merges, deployed targets +
   verification + prune, targets not deployed with exact manual instructions +
   verification + cleanup (clearly marked as not yet deployed), held
   items/reasons, majors, pending commands (always including the Compose
   image-prune cleanup), and failed CI/alerts.

## Helpers and references

- `scripts/health.sh` — CronJob health/verdict.
- `scripts/list-prs.sh [--recent HOURS]` — all-repo PR inventory/checks.
- `scripts/survey-repo.sh <repo>` — read-only onboarding inventory.
- [onboarding.md](references/onboarding.md),
  [infra-hookup.md](references/infra-hookup.md),
  [pr-ops.md](references/pr-ops.md) — detailed playbooks.

Helpers read the repo list via `scripts/repos.sh` from
`config/srv0/values.yaml` (same source as the CronJob), or from `INFRA_REPO`
and `APP_REPOS` when that file is absent. `list-prs.sh` accepts
`GITHUB_TOKEN`, `RENOVATE_GITHUB_TOKEN`, or `GH_TOKEN`; where a private repo's
token lacks Checks read, it falls back to Actions workflow-run jobs (requires
Actions read-only) for PR check results. Never assume an app checkout.
