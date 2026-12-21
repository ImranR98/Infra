# 0016 — Renovate and image policy

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

The homelab and companion app repos depend on many container images, Helm
charts, and Actions. Updates should be routine but infra changes can alter
security boundaries and need a deliberate rollout. Some upstream images publish
only channel tags or are tracked through release managers that cannot provide a
container digest.

## Decision

- Renovate runs as the scheduled `renovate-daily` CronJob in `base`; app repos
  extend `renovate-preset.json` and auto-merge non-major updates after their
  required `test` check. Majors wait on the Dependency Dashboard.
- **Infra PRs are never auto-merged:** review, validate, merge, then deploy.
- Raw image references require a tag and digest; floating/channel tags need a
  digest and are limited to the allowlist in `scripts/check-images.sh`. Documented
  exceptions: tag-only Frigate and Immich server images, tagless
  `rancher/k3s-upgrade`. Never hand-pin an app digest; let Renovate manage it.
- Tool pins such as Helm apply on the next `scripts/prereqs.sh` run; K3s upgrades
  are managed through SUC Plans; Kata version bumps need `kata-runtime.sh install`
  on nodes.

## Why / lesson

Update automation is safe when the blast radius is separated: app repos can
merge minor updates automatically after tests, while IaC changes get human
review and a rollout. The image-policy exceptions exist because some upstream
packaging cannot satisfy the strict pin form; they are explicit so the checker
does not get weakened silently.

## Consequences

Infra updates accumulate until reviewed, and deployments remain manual. Some
images (Frigate/Immich) are tag-tracked rather than digest-pinned; a merged
Kata/K3s/Helm version bump may need an explicit host action.

## Revisit trigger

An upstream starts publishing digests for an exception, or a second operator
needs automated Infra rollouts.

## References

[Guide: Repo, config, and deploy](../guide/01-repo-config-and-deploy.md) ·
[Update and maintain](../how-to/update-and-maintain.md) ·
`renovate.json`, `renovate-preset.json`, `scripts/check-images.sh`
