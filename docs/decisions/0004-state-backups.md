# 0004 — D4TA State Backups

## Decision

Backups are handled by the scheduled **State Backups** task in the external
D4TA FL0W app. It discovers Kubernetes PVCs by `auto-backup: "true"`, copies
app data into `state_backups/snapshots/<UTC timestamp>/` (skipping paths listed
in `backup.infra/exclude`), dumps PostgreSQL through `pods/exec` using the
`d4ta-flow-backup` ServiceAccount, captures Compose state, and writes a
manifest. The newest two snapshots are kept and `state_backups/latest` points
at the newest; Syncthing replicates `state_backups/` to trusted devices.
Restores are manual through `scripts/state-restore.sh`.

The `d4ta-flow-backup` RBAC lives in `srv0-base` and `srv0-apps` and grants pod
discovery/exec in `base` and `apps` only for the Postgres dump path.

## Why

Velero + RustFS and in-cluster Compose pull backups were tried and removed as
too much complexity for this homelab. The existing external D4TA task already
covers Kubernetes PVCs, database dumps, and Compose state with one mechanism
and no extra backup stack, config, or SSH keys in this repo.

## Revisit trigger

D4TA State Backups is retired, or a simpler repo-native backup is chosen.
