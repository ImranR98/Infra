# Storage reference

Lookup tables for storage classes, PVCs, NFS exports, and backup labels. For the
walkthrough, read [Storage and backups](../guide/03-storage-and-backups.md).

## Storage classes and layers

| Class / layer | Backing | Use |
|---|---|---|
| `nfs-apps` | In-cluster NFS server, CSI `nfs.csi.k8s.io`, share `/apps` | Default RWX app data, Postgres, observability stores, SQLite exception `tvtrack` |
| `local-apps` | Upstream `local-path-provisioner` on local disk | SQLite/POSIX workloads (e.g. D4TA FL0W HOME, TAG5); RWO |
| `hostpath` | Static PV/PVC pairs with node affinity | Main tree, host-owned media, one syslog PV on `external-exposed` for logtfy |
| `nfs` | Static PV/PVC pairs with `storageClassName: nfs` (no StorageClass object) | Selected media apps (e.g. Jellyfin, Navidrome) |
| Dedicated NFS exports | Static PV/PVC per app over `/exports/<app>` | Root-entrypoint and fixed-UID microVM state |
| Compose binds | Host paths under `compose_live_state/` (plus selected home paths) | vps0/bigpc/rpi state |

`nfs-apps` StorageClass settings: server
`nfs-server.base.svc.cluster.local`, share `/apps`, `subDir:
${pvc.metadata.namespace}/${pvc.metadata.name}`, `onDelete: retain`,
`mountPermissions: "0777"`, `reclaimPolicy: Retain`, `volumeBindingMode:
Immediate`, `allowVolumeExpansion: false`. Mount options include `nfsvers=4.2`,
`hard`, `noatime`, `nconnect=4`. The mountPermissions parameter applies to new
dynamic claims (and the StorageClass root), not existing/static PVs; sizes are
advisory because NFS has no quota.

## Paths

`platform.paths` in the srv0 values defines:

- `platform.paths.mainParent` (required): Main tree is `<MAIN_PARENT_DIR>/Main`;
  repo checkout defaults to `<MAIN_PARENT_DIR>/Main/Infra`.
- `platform.paths.home` defaults to `mainParent`.
- `platform.paths.infraState` defaults to `<HOME_DIR>/infra_state`.
- `STATE_ROOT` defaults to `INFRA_STATE_DIR`; `COMPOSE_STATE_DIR` is
  `$STATE_ROOT/compose_live_state`; `K3S_STATE_DIR` is
  `$STATE_ROOT/k3s_live_state`.

`targets/srv0/chart/files/nfs-exports.yaml` is the single inventory of
in-cluster NFS exports. The NFS server derives its export table, mounts, and
hostPath volumes from that file. `targets/srv0/chart/templates/_storage.tpl`
provides the `infra.staticNfsPvPvc` helper for the repeated static NFS PV/PVC
pair boilerplate.

Directories under `k3s_live_state/app-data/<namespace>/<PVC>/` back both
`local-apps` and NFS `/exports/apps` subdirectories.

## NFS exports and ownership

All exports serve only the configured LAN CIDR and `10.42.0.0/16`; never `*`.

| Export | Mode | Ownership/anongid | Host directory / use |
|---|---|---|---|
| `/exports` | rw pseudo-root | `root_squash` | NFS root |
| `/exports/media` | ro | `root_squash` | Read-only media |
| `/exports/apps` | rw | `root_squash` | Dynamic `nfs-apps` claims |
| `/exports/nextcloud` | rw | `no_root_squash` | Nextcloud data (microVM root entrypoint) |
| `/exports/meili` | rw | `no_root_squash` | Linkwarden Meilisearch (microVM) |
| `/exports/freshrss` | rw | `no_root_squash` | FreshRSS extensions (microVM) |
| `/exports/remote-access` | rw | `no_root_squash` | VPN keys/profiles |
| `/exports/linkwarden-data` | rw | `no_root_squash` | Linkwarden data (microVM root entrypoint) |
| `/exports/open-webui-pipelines` | rw | `no_root_squash` | Open WebUI Pipelines data |
| `/exports/linkwarden-db` | rw | `root_squash`, anon 999:999 | Linkwarden Postgres |
| `/exports/nextcloud-db` | rw | `root_squash`, anon 999:999 | Nextcloud Postgres |
| `/exports/arrstack-media` | rw | `root_squash`, anon 1000:1000 | Arr-stack media |
| `/exports/immich-library` | rw | `root_squash`, anon 1000:1000 | Immich library |
| `/exports/immich-media` | ro | `root_squash`, anon 1000:1000 | Immich external media |
| `/exports/tvtrack-data` | rw | `root_squash`, anon 1000:1000 | tvtrack SQLite volume |

The six `no_root_squash` and six mapped `root_squash` exports are the only
approved exceptions to `/exports/apps`'s `root_squash`. Do not add another
without reviewing the app entrypoint and updating security notes.

Dedicated PV/PVC pairs include: `nextcloud-data`/`-db`,
`linkwarden-data`/`-db`/`-meili`, `freshrss-extensions`,
`open-webui-pipelines-pv/pvc`, `immich-library-nfs-pv/pvc`,
`immich-external-media-pv/pvc`, `remote-access-amneziawg-pv/pvc`, and
`tvtrack-data-pv/pvc`. Their templates are in
`chart/templates/apps/{nextcloud,linkwarden,freshrss,open-webui,tvtrack}.yaml`,
`apps/immich/storage.yaml`, and `base/services/vpn.yaml`.

## Backup labels and excludes

- `auto-backup: "true"` on a PVC opts its state into D4TA State Backups.
- `backup.infra/exclude: "path1 path2"` skips rebuildable directories/files.
- Current labelled state includes apps such as ntfy, arr-stack PVCs, fmd/fmd-stats,
  FreshRSS data, Frigate config (not recordings), Home Assistant config,
  Immich DB, Jellyfin config (not media), Linkwarden data + DB (the Meilisearch
  PVC is not labelled `auto-backup` in the chart; check whether that is
  intentional before relying on it), Nextcloud data + DB, opodsync,
  qBittorrent config, Syncthing config, D4TA data, tvtrack data (see each
  template for the exact label/exclude set).
- Do not rely on this list as an inventory; the chart PVC templates are
  authoritative and validation/backup discovery follow labels.

Snapshots: newest two under `state_backups/snapshots/<UTC_TIMESTAMP>/` with
`app-data/`, `db-dumps/<NS>/<PVC>/`, `compose/<SRV0|VPS0>/`, and `manifest`;
`latest` points at the newest. Restores and drills:
[Backup and restore](../how-to/backup-and-restore.md).

## Change checklist

1. Verify new/changed PVCs are `Bound`; PVs show expected claimRef/volumeName.
2. Test a write as the app's real UID and check host ownership; restart once to
   catch open-time permission bugs.
3. Keep exports narrow and `/exports/apps` at `root_squash`; keep NFS/static PVs
   on the `hostpath-main` node and the stable NFS Service alias intact.
4. After a share change, stop the app, recreate PV/PVC, deploy, test
   subdirectory mounts first.
5. After an NFS server restart, restart affected workloads or the node if I/O
   hangs.
6. Confirm new stateful PVCs are backed up and excluded paths do not hide user
   data.
7. Check disk capacity and snapshot growth.
8. For Compose, re-run `prereqs.sh` after bind/mount changes and stop the stack
   before a live restore.
