# Backup and restore

Backups are produced by the scheduled D4TA FL0W State Backups task. It copies
PVCs labelled `auto-backup: "true"` (minus `backup.infra/exclude` paths), dumps
PostgreSQL through `pods/exec`, captures Compose state, and writes a manifest
under `state_backups/snapshots/<UTC_TIMESTAMP>/`. The newest two snapshots are
kept and `state_backups/latest` points at the newest.

Syncthing replicates `state_backups/` to trusted devices. That is part of the
backup design but also accepted risk AR-1; see
[Security reference](../reference/security.md#accepted-risks).

## Check what exists

```bash
bash scripts/state-restore.sh list
```

On `srv0`, snapshots live in `state_backups/snapshots/`; the manifest lists
what was included. Also check the backup task logs and Grafana job alerts:

```bash
kubectl -n apps-privileged logs deploy/d4ta-flow --tail=100
```

## Restore (staged by default)

```bash
bash scripts/state-restore.sh restore [snapshot]
bash scripts/state-restore.sh db <NS/PVC> [snapshot]
bash scripts/state-restore.sh compose srv0|vps0 [snapshot]
```

`restore` and `compose` **stage** by default: they unpack/copy without
replacing live data so you can inspect before switching. Options:

- `restore` restores the labelled app-data tree.
- `db <NS/PVC>` restores a database dump (PostgreSQL or SQLite) for that claim.
- `compose srv0|vps0` restores Compose state; `vps0` uses `VPS0_HOST` (defaults
  to `PUBLIC_EXPOSURE_HOST` from `config/srv0/compose.env`) and `SSH_KEY_FILE`
  (defaults to `~/.ssh/id_ed25519`). Override env vars when needed.
- `--live` replaces live data. It may require root and expects the affected app
  stopped first. Back up or stage again before using it.

Useful environment variables include `INFRA_ROOT`, `TMPDIR`, `SSH_KEY_FILE`,
`KNOWN_HOSTS`, and the config/env values the script reads. Do not print config
secrets while debugging.

## PostgreSQL restore drill

1. Pick a snapshot and stage it (`restore` or `db` without `--live`).
2. Restore the dump into a scratch database, not the live one.
3. Verify app startup, login, a write operation, and sequence health.
4. For a real live restore, stop the owning app, use `pg_restore --clean
   --if-exists` with the correct owner/role, then start it and verify writes.

## After storage or restore changes

- Check PVC/PV bindings are `Bound`; no stale `Released` PV was reused.
- Test a write as the app's real UID and inspect host ownership (`ls -ln`).
- Keep NFS exports narrow (LAN + pod CIDR) and `/exports/apps` at `root_squash`.
- Confirm new stateful PVCs carry `auto-backup: "true"` and rebuildable paths
  are excluded without hiding user data.
- After an NFS server restart, restart affected workloads if I/O hangs.
- For Compose, re-run `scripts/prereqs.sh` after adding bind dirs/mounts and
  stop the stack before a live restore.

Full storage contracts and tables: [Storage reference](../reference/storage.md).
