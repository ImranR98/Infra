# Storage and backups

**Goal of this chapter:** understand where persistent data lives, who owns it,
and how snapshots and restores work. **Time:** about 6 minutes.

## Storage concepts in plain English

A **PV** (PersistentVolume) is a piece of cluster storage; a **PVC**
(PersistentVolumeClaim) is a pod's namespaced request for some of it. A
StorageClass provisions PVs dynamically. RWX means a volume can be mounted on
multiple nodes; RWO means one node. None of this removes the need for apps to
tolerate concurrent writers.

Most durable state is a host directory under
`<INFRA_STATE_DIR>/k3s_live_state/app-data/` exposed through the in-cluster NFS
server, or inside the Main tree under `<MAIN_PARENT_DIR>/Main`. A few workloads
need local disk or a special export; those exceptions are deliberate.

`root_squash` maps container root to `nobody` on the NFS server, which breaks
root entrypoints that try to chown/chmod files. Non-root UIDs (such as
Postgres 999 or `platform.uid`) pass numerically. `no_root_squash` is limited to
reviewed dedicated exports for root-running entrypoints. Kata's `virtiofsd`
opens shared paths as host root even when the guest process has another UID, so
writable microVM NFS also needs dedicated exports with either `no_root_squash`
or an explicit UID/GID mapping.

`platform.uid` is the host user's UID/GID (from `init-config --detect` and
machine facts). Workloads use it so files stay host-owned. Changing it or mixing
owners causes permission errors; `fsGroup` cannot fix NFS root-squash opens.

## The storage layers

| Layer | Backing | Use |
|---|---|---|
| `nfs-apps` | In-cluster NFS server, CSI `nfs.csi.k8s.io`, share `/apps` | Default RWX app data, Postgres, observability stores |
| `local-apps` | `local-path-provisioner` on srv0 local disk | SQLite and POSIX workloads needing a real filesystem; RWO |
| `hostpath` static PVs | Local PV with node affinity | Main tree, shared media, selected host paths |
| `nfs` static PVs | Static NFS PV/PVC pairs (no StorageClass object) | Media/PV pairs such as Jellyfin and Navidrome |
| Dedicated NFS exports | Per-app static PVs over `/exports/<app>` | Root-entrypoint and fixed-UID microVM state |
| Compose binds | Per-target host binds | Compose state under `compose_live_state/` and selected home paths |

Host paths are derived from `platform.paths` in the srv0 values (defaults are
under `mainParent`). Real values live in gitignored config; scripts resolve the
deploy user's home even under sudo so restores do not land under root's home.

### The in-cluster NFS server

`targets/srv0/chart/templates/base/storage/nfs-server.yaml` runs a single-replica
NFS server built from `targets/srv0/nfs-server/`. It exports a pseudo-root
`/exports`, read-only media, the dynamic RWX share `/exports/apps`
(`root_squash`), and dedicated per-app exceptions. Client access is narrowed to
the LAN CIDR plus the pod CIDR; never `*`.

Reviewed dedicated exports:

- `no_root_squash` for root-running entrypoints: `nextcloud`, `meili`,
  `freshrss`, `remote-access`, `linkwarden-data`, `open-webui-pipelines`.
- Mapped `root_squash` for fixed-UID data: `linkwarden-db` and `nextcloud-db`
  (999), plus `arrstack-media`, `immich-library`, read-only `immich-media`, and
  `tvtrack-data` (1000).
- `/exports/apps` itself stays `root_squash`. New dynamically provisioned
  `nfs-apps` claims get `mountPermissions: "0777"` from the StorageClass;
  existing/static PVs may not carry that parameter.

Full export and PV tables: [Storage reference](../reference/storage.md).

## How a PVC becomes app state

- **Shared app data / databases:** a PVC in `apps` binds a dynamic `nfs-apps`
  PV. The CSI driver creates a subdirectory under
  `app-data/<namespace>/<PVC>/`; deletion is retained rather than silently
  wiping data.
- **SQLite/POSIX stores:** use `local-apps` (for example D4TA FL0W's HOME and
  TAG5's SQLite volume) because NFS locking is weak.
- **tvtrack SQLite exception:** tvtrack runs in a microVM and stores its SQLite
  database on a dedicated mapped NFS export with rollback-journal mode
  (`SQLITE_JOURNAL_MODE=DELETE`), one replica, and UID 1000. This is the one
  documented SQLite-on-NFS exception.
- **Main tree and media:** static `hostpath` PVs on the
  `infra.local/hostpath-main` node (and one syslog PV on
  `external-exposed` for logtfy). These are host-owned data, not app scratch.
- **Dedicated microVM exports:** for the apps listed above, the PV points at
  `/exports/<app>` with the reviewed ownership setting. This exists because
  `virtiofsd` opens files as host root; it is not a general invitation to add
  exceptions.
- **Compose state:** bind mounts under `compose_live_state/` (for example vps0
  Traefik state) are captured separately by the backup task.

## Backups

Backups are label-driven: a scheduled **D4TA FL0W State Backups** task in
`apps-privileged` discovers PVCs labelled `auto-backup: "true"`, copies app data
into `state_backups/snapshots/<UTC_TIMESTAMP>/`, excludes rebuildable paths
listed in `backup.infra/exclude`, dumps PostgreSQL through `pods/exec` using
the scoped `d4ta-flow-backup` ServiceAccount, captures Compose state, and writes
a manifest. The newest two snapshots are kept; `latest` points at the newest.

What gets backed up: opted-in app state, databases, Compose state, and the
manifest. What does not: bulk/replaceable media, caches, rebuildable indexes,
unlabelled volumes (such as recordings), and host-only data unless explicitly
included. A label comment is not proof: check the actual claim template and
verify the next run. The backup set currently includes state such as
`tvtrack-data-pvc`; do not assume an older list from memory.

Syncthing replicates `state_backups/` (and the rest of the Infra tree) to
trusted devices; see accepted risk AR-1 in the security reference. Snapshots are
therefore available even if `srv0` is lost, but they share the trust boundary of
those devices.

Restores are **manual and staged by default** via `scripts/state-restore.sh`:
`list`, `restore [snapshot]`, `db <NS/PVC> [snapshot]`, and
`compose srv0|vps0 [snapshot]`. Staging copies data without replacing live
state; `--live` replaces data, may need root, and expects apps stopped. For a
Postgres drill, restore into a scratch database, verify startup, login, a write,
and sequence health before touching production. Full steps:
[Backup and restore how-to](../how-to/backup-and-restore.md).

## Sharp edges

- Static PVs are immutable; stale hard NFS mounts may need client restarts.
- After an NFS server restart, restart affected workloads or the node if I/O
  hangs.
- Changing `platform.uid` after data exists causes ownership mismatches.
- Recreating a PV/PVC after a share change can leave old claims pointing at the
  wrong directory; test subdirectory mounts first.
- Never widen `/exports/apps` or add a dedicated export without reviewing the
  entrypoint and updating security notes.

### Why it is built this way

- **In-cluster NFS + local-apps + static hostpath** gives shared RWX app data,
  a real filesystem for SQLite, and pinned host-owned data without adding an
  external NAS.
- **Dedicated exports are exceptions, not the default:** the earlier broad
  `no_root_squash`/`*` export model was too permissive; the current ownership
  split was learned from real mount/chown failures. See
  [decision 0011](../decisions/0011-storage-ownership-and-nfs-exceptions.md).
- **D4TA State Backups rather than a separate backup stack:** it already covers
  PVCs, database dumps, and Compose state; Velero/RustFS and SSH pull backups
  were tried and removed as extra complexity. See
  [decision 0013](../decisions/0013-d4ta-state-backups.md).

---

**Previous:** [Platform, workloads, and apps](02-platform-workloads-and-apps.md) · **Next:** [Network and egress](04-network-and-egress.md)
