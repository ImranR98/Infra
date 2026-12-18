# 0004 — Velero + RustFS backups

## Decision

Velero with the node-agent Kopia uploader backs up labelled Kubernetes PVCs to
an in-cluster RustFS S3 endpoint. Volume selection is explicit:
`auto-backup=true` volumes use file-system backup, `backup.infra/skip=true` and
all other volumes are skipped. Velero schedules cover daily and monthly
retention. Postgres pods produce a logical dump before their volume copy.

The RustFS repository lives on `srv0`'s local disk. Off-machine copying is
handled outside this repo by the existing Syncthing/rustic arrangement. Compose
state is out of scope for this chart; the legacy external D4TA State Backups
task remains the interim path until a simpler Compose backup is added.

No user-managed backup encryption keys are required: Velero uses its built-in
Kopia repository credential (the `velero-repo-credentials` Secret is left to
Velero). Kopia still performs its internal encryption with the default/empty
key; data at rest is protected by the separately encrypted destination. RustFS
access keys/secret are storage API credentials only, kept in gitignored config
and a cluster Secret.

## Why

The previous D4TA State Backups task lived outside this repo, wrote plain
`state_backups` snapshots, and exposed broad pod-exec RBAC solely for dumps.
Velero gives standard schedules, retention, restore tooling and file-level
backups for Kubernetes PVCs. Explicit labels prevent silent gaps. Compose state
remains on the legacy external path until a simpler host-local approach is
chosen.

Velero 1.19 does not implement filesystem path exclusions in volume policies,
so the old `backup.infra/exclude` annotations were removed; rebuildable caches
are split into separate PVCs or excluded by volume.

## Revisit trigger

Multi-node storage, an off-site S3 target, or native Velero content-exclusion
support that removes the need to separate cache volumes.
