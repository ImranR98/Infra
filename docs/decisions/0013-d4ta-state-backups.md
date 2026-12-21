# 0013 — D4TA State Backups, not a separate backup stack

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

The homelab needs backups of Kubernetes app state, PostgreSQL dumps, and Compose
state. Velero + RustFS and SSH-based Compose pull backups were tried and
removed: they added a backup stack, storage service, config, and SSH keys to
maintain. The external D4TA suite already had a scheduled State Backups task.

## Decision

- Backups are handled by the scheduled D4TA FL0W State Backups task in
  `apps-privileged`. It discovers PVCs by `auto-backup: "true"`, copies app data
  to `state_backups/snapshots/<UTC_TIMESTAMP>/` minus `backup.infra/exclude`
  paths, dumps PostgreSQL through `pods/exec` using the scoped
  `d4ta-flow-backup` SA, captures Compose state, and writes a manifest.
- Keep the newest two snapshots; `latest` points at the newest. Syncthing
  replicates `state_backups/` (and the Infra tree) to trusted devices.
- Restores are manual via `scripts/state-restore.sh`, staged by default;
  `--live` replaces live data and expects apps stopped.

## Why / lesson

On a small single-node homelab, one label-driven mechanism covering PVCs, DBs,
and Compose state beat a separate backup stack. The tradeoff is explicit:
backups depend on the D4TA task and share Syncthing's trust boundary (AR-1).
Backups are only useful if restores are practiced; the restore drill is part of
the runbook, not an afterthought.

## Consequences

Backup membership is label-driven, so a new PVC is not backed up until labelled.
A label comment is not proof—verify the actual claim and next snapshot. DB dumps
use scoped RBAC in `apps` and `base` (AR-20). The task logs live in
`apps-privileged`.

## Revisit trigger

D4TA State Backups is retired, a simpler repo-native mechanism appears, or a
restore drill shows it cannot meet recovery needs.

## References

[Storage reference](../reference/storage.md#backup-labels-and-excludes) ·
[Backup and restore](../how-to/backup-and-restore.md) ·
[Security AR-1/AR-20](../reference/security.md#accepted-risks)
