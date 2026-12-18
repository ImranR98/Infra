# Storage and backups

Back to [docs index](../README.md).

> **Current backup implementation:** Velero + RustFS in
> `targets/srv0/k3s-backup` (enable via the optional `backup:` block in
> `config/srv0/values.yaml`, documented in `targets/srv0/config_template/values.yaml`).
> PVCs opt in with `auto-backup: "true"` and explicit `"false"` otherwise;
> path-level `backup.infra/exclude` annotations are obsolete. Postgres pods dump
> logically before backup. Compose state is not covered by Velero; the legacy
> D4TA State Backups task remains the interim Compose-state backup until a
> simpler replacement is added. Off-machine replication of RustFS is external.
> See [ADR 0004](../decisions/0004-velero-rustfs-backups.md). The D4TA State
> Backups and `state_backups` sections below describe that legacy path and the
> old snapshots.

This page explains where persistent data physically lives in this homelab, how
Kubernetes and Compose expose it to containers, how the in-cluster NFS server
and its permission rules work, and how snapshots, Syncthing, and manual
restores fit together.

## The one-sentence version

Most durable state is a directory on `srv0`'s host filesystem exposed as a
Kubernetes PersistentVolume (or a Compose bind mount); labelled Kubernetes
volumes are backed up by Velero to in-cluster RustFS, while Compose state
remains on the legacy Syncthing-replicated `state_backups` path until replaced.

```text
srv0 host filesystem (LUKS root)
|
+-- <MAIN_PARENT_DIR>/Main/                 static hostpath PVs (local PV + nodeAffinity)
|     +-- Media, Documents, Backups, ...     bind-mounted into pods via PV/PVC pairs
|     +-- Infra/                            repo checkout (config/, state_backups/)
|
+-- <INFRA_STATE_DIR>/                      runtime state root (default ~/infra_state)
      +-- compose_live_state/               Compose bind state (vps0, bigpc, rpi, ...)
      +-- k3s_live_state/app-data/          local-apps PVs AND NFS /exports/apps
            +-- <namespace>/<pvc>/          one directory per persistent claim

Kubernetes pod
  PVC --bind--> PV
                +-- nfs-apps  -> CSI nfs.csi.k8s.io -> ClusterIP Service
                |                                   -> nfs-server pod (platform)
                |                                   -> /exports/apps (root_squash)
                |                                      or a dedicated /exports/<app>
                |                                      (reviewed scoped exports)
                +-- local-apps -> local-path-provisioner on srv0 local disk (RWO)
                +-- hostpath   -> static local PV pinned to hostpath-main node
  mountPath inside container (files are owned by the container's UID on the host)

state_backups/ (inside repo, Syncthing-replicated)
  +-- snapshots/<UTC timestamp>/             newest two kept, `latest` -> newest
  |     +-- app-data/                        labelled PVC copies, minus excludes
  |     +-- db-dumps/<ns>/<pvc>/             postgres.dump or SQLite files
  |     +-- compose/<srv0|vps0>/             Compose state tree
  |     +-- manifest
  +-- latest -> snapshots/<newest>
```

Placeholders used below: `<MAIN_PARENT_DIR>`, `<HOME_DIR>`, `<INFRA_STATE_DIR>`,
`<SERVICES_DOMAIN>`, `<MY_UID>`, `<LAN_CIDR>`, `<ns>`, `<pvc>`, `<VPS0_HOST>`.

---
## 1. Storage concepts from scratch

### PV, PVC, StorageClass, and CSI
A **PersistentVolume (PV)** is the cluster-wide storage resource; a
**PersistentVolumeClaim (PVC)** is a namespaced request for it. One PV binds to
one PVC — think of the PV as a storage locker and the PVC as the ticket assigned
to a pod. A **StorageClass** creates PVs on demand; a **CSI driver** performs
the mount/unmount. `nfs-apps` uses `nfs.csi.k8s.io`; `local-apps` uses
`local-path-provisioner`. Static claims name a PV with `volumeName`, or a PV's
`claimRef` pre-binds the pair.

**Access modes:** ReadWriteMany (RWX) permits mounting by pods on multiple
nodes; ReadWriteOnce (RWO) permits read-write mounting on one node. Apps must
still tolerate concurrent writers on RWX. **Reclaim policy `Retain`** means
deleting a PVC does not delete the data; `nfs-apps` also sets `onDelete:
retain` so the per-PVC subdirectory stays. A Released PV needs manual handling
before reuse.

Mount options used by `nfs-apps` and the dedicated NFS PVs: `nfsvers=4.2` (the
server serves TCP NFSv4.2 only), `hard` (keep retrying I/O if the server is
unreachable; a stale mount can hang a pod), `noatime` (no metadata update on
reads), and `nconnect=4` (up to four TCP connections per mount).

### NFS exports and root_squash
NFS exports a directory over the network; export lines allow client ranges and
set options such as read-only and squash settings. **`root_squash`** is the key
surprise: a container acting as UID 0 over an export with `root_squash` is
treated as `nobody` (typically UID 65534), so it cannot `chown` files, change
permissions it does not own, or create root-owned files. Non-root UIDs such as
PostgreSQL's 999 or `<MY_UID>` pass through unchanged because NFS carries
numeric IDs, not usernames. **`no_root_squash`** disables that protection; this
repo keeps `/exports/apps` on `root_squash` and uses dedicated exports for root
entrypoints and Kata microVMs. Kata's virtiofsd performs host `open()`/I/O as
root even when the guest process runs as another UID, so plain `/exports/apps`
makes non-world-writable files fail. MicroVM writes therefore use
`no_root_squash` (root-running apps) or `root_squash,anonuid/anongid` mapping
the client root to the workload UID (PostgreSQL 999; arr media 1000).

### UIDs, `MY_UID`, fsGroup, and SELinux
Linux files belong to numeric UIDs/GIDs. `MY_UID` is the host user's UID/GID:
`scripts/init-config.sh srv0 --detect` writes the detected UID to config;
`scripts/common.sh` defaults it to the invoking user's UID (1000 when root) and
writes it into each Compose machine-fact `.env`. Many workloads run as
`runAsUser`/`runAsGroup`/`fsGroup` or `PUID`/`PGID` equal to `MY_UID`, keeping
Main-tree files owned by the host user. Changing `MY_UID` after files exist or
mixing container UIDs with another owner causes permission errors. `fsGroup` is
not a fix on NFS: Immich's Postgres template avoids it because kubelet's root
open of the NFS mount is squashed before it can inspect or chown the tree.
SELinux is active on `srv0` ([Security](../reference/security.md)): shared-tree pods use
`spc_t`/`s0` so shared files stay readable by containers and backup pods, while
Immich uses verified `container_t` with `s0`. Changing a pod's SELinux context
can cause denials that look like permission errors.

---
## 2. The layers in this homelab

| Layer | Backing | Host location |
|---|---|---|
| `nfs-apps` (default) | In-cluster NFS server, share `/apps`, CSI `nfs.csi.k8s.io` | `<INFRA_STATE_DIR>/k3s_live_state/app-data/<ns>/<pvc>` |
| `local-apps` | Pinned `local-path-provisioner` on srv0 local disk | Same `app-data/<ns>/<pvc>/` tree |
| `hostpath` static PVs | `local.path` PV + `nodeAffinity` (not a dynamic class) | Main tree and selected host paths |
| Dedicated NFS exports | Static NFS PVs over `/nextcloud`, `/meili`, `/freshrss`, `/remote-access`, `/linkwarden-data`, `/linkwarden-db`, `/nextcloud-db`, `/open-webui-pipelines`, `/arrstack-media`, `/immich-library`, `/immich-media` | Specific `app-data/...` directories and read-only Media |
| Compose bind mounts | Per-target `docker compose` binds | `<INFRA_STATE_DIR>/compose_live_state/...` (plus some home paths) |

Paths come from `targets/srv0/k3s-common/templates/_paths.tpl`:
`MAIN_PARENT_DIR` is required; `<MAIN_PARENT_DIR>/Main` is the Main tree and
`<MAIN_PARENT_DIR>/Main/Infra` the default repo. `HOME_DIR` defaults to
`MAIN_PARENT_DIR`; `INFRA_STATE_DIR` defaults to `<HOME_DIR>/infra_state`
(`~/infra_state`). Scripts resolve the checkout owner's home so root-run
restores use the deploy user's tree, not root's `HOME`. `scripts/common.sh`
exports `STATE_ROOT` (default `INFRA_STATE_DIR`), `COMPOSE_STATE_DIR`
(`$STATE_ROOT/compose_live_state`), and `K3S_STATE_DIR`
(`$STATE_ROOT/k3s_live_state`). `ansible/k3s-host.yml` / `ansible/compose-host.yml` create the state dirs
(`compose_live_state`, `k3s_live_state`, `k3s_live_state/app-data`) and installs
NFS client packages (`nfs-utils`/`nfs-common`).

### Storage classes
**`nfs-apps`** (`csi-driver-nfs.yaml`) is the default class: `provisioner:
nfs.csi.k8s.io`, `server: nfs-server.base.svc.cluster.local`, `share: /apps`,
`subDir: ${pvc.metadata.namespace}/${pvc.metadata.name}`, `onDelete: retain`,
`mountPermissions: "0777"`, mount options (`nfsvers=4.2`, `hard`, `noatime`,
`nconnect=4`), `reclaimPolicy: Retain`, `volumeBindingMode: Immediate`, and
`allowVolumeExpansion: false`. Sizes are advisory (the template notes NFS has
no quota). `mountPermissions: "0777"` applies to new claim roots; the comment
explains that under `root_squash` the fresh claim root is owned by `nobody`
(the squashed root), so the node driver's chmod is performed by the owner and
succeeds. Existing PVs lack the parameter and are unaffected. The chart installs
pinned `csi-driver-nfs` `4.13.6` in `kube-system` with the snapshot CRDs and
controller sidecar enabled (preventing csi-snapshotter error logs); this repo
defines no VolumeSnapshot backups.

**`local-apps`** (`local-apps.yaml`) is the RWO local twin: pinned
`local-path-provisioner` `0.0.38` runs in `platform` (its helper pods mount
`hostPath`, rejected by baseline `base`), uses the same `<namespace>/<pvc>/`
layout under `app-data`, `Retain`, and `WaitForFirstConsumer`, and is
restricted to `infra.local/hostpath-main=true`. It exists because SQLite/POSIX
workloads need a real filesystem: on NFS the client drops the page cache on
every `fcntl` lock, serializing SQLite WAL transactions.

**Static `hostpath` PV/PVC pairs** (`host-volumes.yaml`, `d4ta-storage.yaml`)
use `storageClassName: hostpath`, `local.path`, `Retain`, and `nodeAffinity`
for `infra.local/hostpath-main=true` or `infra.local/external-exposed=true`.
Despite the name they are Kubernetes `local` PVs pre-bound with `volumeName`.
One PV binds one PVC, so sharing a tree with another namespace needs a second
pair. `ansible/roles/k3s_host` sets both labels via
`k3s_host_hostpath_main`/`k3s_host_external_exposed` (default true for a server,
false for an agent); it does not remove labels from an old node. Keep one
`hostpath-main` node; the NFS server and static PVs belong there.

| PV/PVC base | Host path | Namespace |
|---|---|---|
| `hostpath-main-node-main` | `<MAIN_PARENT_DIR>/Main` | `apps-privileged` |
| `hostpath-main-node-devicesync` | `<MAIN_PARENT_DIR>/deviceSync` | `apps-privileged` |
| `hostpath-main-node-backups` / `-documents` | `<MAIN_PARENT_DIR>/Main/{Backups,Documents}` | `apps-privileged` |
| `hostpath-main-node-d4ta-watxt` | `<D4TA_WATXT_DATA_PATH>` or Main/Backups/WhatsApp TXT | `apps-privileged` |
| `hostpath-main-node-file-pipelines` | `<MAIN_PARENT_DIR>/.file-pipelines` | `apps-privileged` |
| `hostpath-main-node-media` | `<MEDIA_DIR_PATH>` or `<MAIN_PARENT_DIR>/Main/Media` | `apps` |
| `hostpath-main-node-media-privileged-pv` (PVC `hostpath-main-node-media-pvc`) | Same media path | `apps-privileged` |
| `hostpath-main-node-whatsapp` | `<MAIN_PARENT_DIR>/Main/WhatsApp` | `apps` |
| `external-exposed-node-syslog` (PV `...-pv`, PVC `...-pvc`) | `<JOURNAL_DIR>` or `/var/log/journal` (`apps`) | `apps` |
| `d4ta-config-pv/pvc`, `d4ta-ledger-pv/pvc` | `<D4TA_CONFIG_PATH>` or Main/Code/Apps/D4TA/config; `<D4TA_LEDGER_PATH>` or Main/Documents/Balance | `apps-privileged` |

Media has both `apps` and `apps-privileged` pairs over the same directory
because one PV cannot bind across namespaces; the comment warns not to run two
writers on the same files even though both are RWX.

### Static NFS PVs and Compose state

| PV | Share | Host layout / PVC |
|---|---|---|
| dynamic `nfs-apps` | `/apps` | `app-data/<ns>/<pvc>` via `subDir` |
| `nextcloud-data-pv` | `/nextcloud` | `app-data/apps/nextcloud-data-pvc`; `apps/nextcloud-data-pvc` |
| `linkwarden-data-pv` | `/linkwarden-data` | `app-data/apps/linkwarden-data-pvc`; `apps/linkwarden-data-pvc` |
| `linkwarden-db-pv` | `/linkwarden-db` | `app-data/apps/linkwarden-db-pvc`; `apps/linkwarden-db-pvc` |
| `linkwarden-meili-pv` | `/meili` | `app-data/apps/linkwarden-meili-pvc`; `apps/linkwarden-meili-pvc` |
| `nextcloud-db-pv` | `/nextcloud-db` | `app-data/apps/nextcloud-db-pvc`; `apps/nextcloud-db-pvc` |
| `open-webui-pipelines-pv` | `/open-webui-pipelines` | `app-data/apps/open-webui-pipelines-pvc`; `apps/open-webui-pipelines-pvc` |
| `arrstack-media-pv` | `/arrstack-media` | `app-data/apps/arrstack-media-pvc`; `apps/arrstack-media-pvc` |
| `arrstack-media-privileged-pv` | `/arrstack-media` | Same host dir; `apps-privileged/arrstack-media-pvc` |
| `immich-library-nfs-pv` | `/immich-library` | `app-data/apps/immich-library-pvc`; `apps/immich-library-nfs-pvc` |
| `immich-external-media-pv` | `/immich-media` | `<MEDIA_DIR_PATH>` or `<MAIN_PARENT_DIR>/Main/Media` (read-only); `apps/immich-external-media-pvc` |
| `freshrss-extensions-pv` | `/freshrss` | `app-data/apps/freshrss-extensions-pvc`; `apps/freshrss-extensions-pvc` |
| `remote-access-amneziawg-pv` | `/remote-access` | `app-data/base/remote-access-amneziawg-pvc` (legacy `base`); `platform/remote-access-amneziawg-pvc` |
| `jellyfin-tv/youtube-pv`, `navidrome-music-pv` | `/media/TV`, `/media/YouTube`, `/media/Music` | Read-only `/exports/media`; `apps` |

The dedicated exception PVs set `claimRef`/`volumeName`, `mountOptions`
(`nfsvers=4.2`, `hard`, `noatime`, `nconnect=4`), and `Retain`. The arrstack
pair shares one dedicated export, one PV/PVC per namespace. The media PVs bind by
`volumeName` with `storageClassName: nfs`; no StorageClass named `nfs` exists in
the repo, so treat them as static pairs. They also omit `mountOptions` even
though the server serves TCP NFSv4.2 only.

Compose bind mounts persist host dirs under `${COMPOSE_STATE_DIR}`: on `vps0`,
Authelia config/Redis, Traefik ACME/logs, CrowdSec data, web UI DB, Plausible
Postgres/ClickHouse/data, Send uploads, Shlink, Uptime Kuma, MeTube downloads,
IKOM, Attention Game, Our Times, and D4TA agent
state (the D4TA agent also mounts the whole `${COMPOSE_STATE_DIR}` read-only at
`/data/state`); `bigpc` has D4TA agent state and `rpi` go2rtc
config/password. `srv0`'s
Compose file is only the public-exposure sidecar with read-only config/script
binds (no state bind today), though restore supports `srv0`. `ansible/compose-host.yml`
(or `ansible/k3s-host.yml` on srv0) creates `$STATE_ROOT/` bind dirs owned by
`<MY_UID>`, chowns mounted secret
files so containers running as `<MY_UID>` can read them, and seeds
`traefik/acme/acme.json` (0600) for the vps0 `/acme` mount. Docker-created root
bind dirs are a common permission failure. Binds outside the state tree (Syncthing homes, llama
model trees) are not part of Compose state restore.

---
## 3. The in-cluster NFS server

`targets/srv0/k3s-base/templates/nfs-server.yaml` runs a single-replica
`Deployment` `nfs-server` in `platform` with `strategy: Recreate` and
`nodeSelector: infra.local/hostpath-main: "true"`. It is a normal pod-network
Deployment (not `hostNetwork`), reached through the ClusterIP Service; only the
CSI node plugin is hostNetwork.

- **Image/kernel setup**: built by `nfs-server-src/` (Alpine 3.25 +
  `nfs-utils` + `entrypoint.sh`) and digest-pinned by `build.sh`; privileged
  `nfs-modules` init runs `modprobe nfs nfsd` with host `/lib/modules`.
- **Process**: privileged container mounts the export host dirs and
  `/proc/fs/nfsd`, runs `rpc.nfsd --tcp --no-udp --port 2049 --grace-time 10
  --nfs-version 4.2 --no-nfs-version 3` and `rpc.mountd` (port 32767, NFSv4.2
  only). A `postStart` hook raises `/proc/fs/nfsd/threads` to 64 once the first
  thread exists (default 8 stalled clients under bursts). Readiness/liveness
  probe TCP 2049.
- **Service/NetworkPolicy**: ClusterIP `nfs-server:2049` in `platform`, plus a
  stable `ExternalName` Service `nfs-server` in `base` pointing to
  `nfs-server.platform.svc.cluster.local`, preserving
  `nfs-server.base.svc.cluster.local` for existing PVs. `allow-nfs-ingress`
  admits only `<LAN_CIDR>` (hostNetwork CSI node plugin / node admin) and
  `10.42.0.0/16` (CNI pod traffic) on TCP 2049; export lines use the same
  ranges, never a wildcard client.

Exports (ConfigMap `nfs-etab`, rendered into `/var/lib/nfs/etab`):

| Export | Mode | Options | Host directory |
|---|---|---|---|
| `/exports` (NFSv4 pseudo-root) | rw | `fsid=0,crossmnt`, `root_squash` | `emptyDir` |
| `/exports/media` | ro | `fsid=9`, `root_squash` | `<MEDIA_DIR_PATH>` or `<MAIN_PARENT_DIR>/Main/Media` |
| `/exports/apps` | rw | `fsid=8,crossmnt`, `root_squash` | `<INFRA_STATE_DIR>/k3s_live_state/app-data` |
| `/exports/nextcloud` | rw | `fsid=30`, `no_root_squash` | `.../app-data/apps/nextcloud-data-pvc` |
| `/exports/meili` | rw | `fsid=31`, `no_root_squash` | `.../app-data/apps/linkwarden-meili-pvc` |
| `/exports/freshrss` | rw | `fsid=32`, `no_root_squash` | `.../app-data/apps/freshrss-extensions-pvc` |
| `/exports/remote-access` | rw | `fsid=33`, `no_root_squash` | `.../app-data/base/remote-access-amneziawg-pvc` |
| `/exports/linkwarden-data` | rw | `fsid=34`, `no_root_squash` | `.../app-data/apps/linkwarden-data-pvc` |
| `/exports/linkwarden-db` | rw | `fsid=35`, `root_squash,anonuid=999,anongid=999` | `.../app-data/apps/linkwarden-db-pvc` |
| `/exports/nextcloud-db` | rw | `fsid=36`, `root_squash,anonuid=999,anongid=999` | `.../app-data/apps/nextcloud-db-pvc` |
| `/exports/open-webui-pipelines` | rw | `fsid=37`, `no_root_squash` | `.../app-data/apps/open-webui-pipelines-pvc` |
| `/exports/arrstack-media` | rw | `fsid=38`, `root_squash,anonuid=1000,anongid=1000` | `.../app-data/apps/arrstack-media-pvc` |
| `/exports/immich-library` | rw | `fsid=39`, `root_squash,anonuid=1000,anongid=1000` | `.../app-data/apps/immich-library-pvc` |
| `/exports/immich-media` | ro | `fsid=40`, `root_squash,anonuid=1000,anongid=1000` | `<MEDIA_DIR_PATH>` or `<MAIN_PARENT_DIR>/Main/Media` |

All export client lists are `<LAN_CIDR>` plus `10.42.0.0/16`. These are the
same host directories as the app claims, not copies. The six `no_root_squash`
shares are for root entrypoints/apps: `/exports/nextcloud` (upstream entrypoint
edits/chowns data), `/exports/meili` (Meilisearch root-owned tree),
`/exports/freshrss` (root chown/chmod entrypoint), `/exports/remote-access`
(root keygen writes VPN keys with `umask 077`, `chmod 700 /wg`, `chmod 600`
files), `/exports/linkwarden-data` (Linkwarden runs as root), and
`/exports/open-webui-pipelines` (Pipelines runs as root). The five mapped
exports keep `root_squash` while mapping client root to the app's non-root UID:
`/exports/linkwarden-db` and `/exports/nextcloud-db` map to PostgreSQL's 999;
`/exports/arrstack-media` maps to UID/GID 1000 for the arr stack (and Jellyfin
still reads the same tree); `/exports/immich-library` and read-only
`/exports/immich-media` map to UID/GID 1000 for the Immich API in Kata and its
runc GPU worker. `/exports/immich-media` exists because many files in Media are
not world-readable, so `/exports/media`'s plain `root_squash` would fail through
virtiofsd's host-root open. Do not add another `no_root_squash` export without
reviewing the entrypoint and documenting it; these are resolved control AR-8 in
[Security](../reference/security.md#accepted-risks).

---
## 4. How a PVC becomes app state

### Dedicated mapped exports: microVM Postgres, arr media, and Immich

`linkwarden-db-pvc` and `nextcloud-db-pvc` (`apps`) bind static PVs over
`/linkwarden-db` and `/nextcloud-db`, pointing at the existing host directories
`.../app-data/apps/linkwarden-db-pvc` and `.../app-data/apps/nextcloud-db-pvc`.
Both Postgres containers run as UID/GID 999 (`runAsNonRoot`, no root chown, no
`fsGroup`; the claim root is 0777 so a fresh claim can create its data dir
directly). Because Kata virtiofsd opens shared paths as host root, a plain
`root_squash` export would map those opens to `nobody`; the exports use
`root_squash,anonuid=999,anongid=999` so client root is still squashed, to the
app UID rather than NFS root. The pod sees its database files as 999 and the
host sees them under the claim directory owned by numeric 999. Both PVCs carry
`auto-backup: "true"` for snapshot discovery and the Postgres dump path.

`arrstack-media-pv` (`apps`) and `arrstack-media-privileged-pv`
(`apps-privileged`) are static PVs over `/arrstack-media`, sharing the existing
host directory `.../app-data/apps/arrstack-media-pvc`; the arr-stack microVM,
Jellyfin, and qBittorrent use them. The export uses
`root_squash,anonuid=1000,anongid=1000` so root-entrypoint LinuxServer
containers and virtiofsd's host-root opens act as UID/GID 1000. The media tree
is deliberately not labelled `auto-backup`.

`immich-library-nfs-pv`/`immich-library-nfs-pvc` (`apps`) replace the old dynamic
library claim with the same host directory `.../app-data/apps/immich-library-pvc`
over `/immich-library`, mapped to UID/GID 1000 for the API microVM and the runc
GPU worker. `immich-external-media-pv`/`immich-external-media-pvc` mount
`/immich-media` read-only at `/external`; both Immich pods run as UID 1000 and
read the existing Media tree through the mapped export. The old dynamic
`immich-library-pvc` claim is removed. Jellyfin, GPU `immich-worker`, and ML
remain runc.

### Root-entrypoint and microVM exceptions: Nextcloud data, Linkwarden, Pipelines

`nextcloud-data-pvc` (`apps`) binds static `nextcloud-data-pv` by `volumeName`
(the PV also has `claimRef`) using `/nextcloud` and host path
`.../app-data/apps/nextcloud-data-pvc`. Nextcloud starts as root, drops to
`www-data`, and has `CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `SETGID`, `SETUID`, and
`NET_BIND_SERVICE`. Root chown/chmod succeeds because `/exports/nextcloud` is
`no_root_squash`; root-owned files stay root-owned on the host. Its label is
`auto-backup: "true"` with exclude `"apps core dist 3rdparty lib custom_apps"`.
`linkwarden-data-pvc` (static `linkwarden-data-pv`, `/linkwarden-data`, host
`.../app-data/apps/linkwarden-data-pvc`) and `open-webui-pipelines-pvc` (static
`open-webui-pipelines-pv`, `/open-webui-pipelines`, host
`.../app-data/apps/open-webui-pipelines-pvc`) use the same reviewed
`no_root_squash` pattern because Linkwarden and Pipelines run as root inside
Kata. `linkwarden-data-pvc`, `linkwarden-db-pvc`, and `linkwarden-meili-pvc`
carry `auto-backup: "true"`; `open-webui-pipelines-pvc` is unlabelled (it only
holds pipeline code/configuration). `freshrss-extensions-pvc` uses the same
dedicated `no_root_squash` export/root-entrypoint pattern and is labelled
`auto-backup: "true"` without an exclude annotation.
`platform/remote-access-amneziawg-pvc` also uses a dedicated export for the
root keygen entrypoint, but has no `auto-backup: "true"` label (see backup
discovery pitfalls).

### `local-apps`: D4TA FL0W home and TAG5

`d4ta-flow-home-pvc` (`apps-privileged`, 2Gi RWO, `local-apps`) is FL0W's HOME.
Its `prepare-runtime` init runs as root with `CHOWN`, `FOWNER`, and
`DAC_OVERRIDE` to chown the HOME/cache/venv tree to `security.uid`/`gid`
(default 1000). That root `chown` works on local disk but would fail under NFS
`root_squash`; the template says this is intentionally runtime cache/venv data,
not shared NFS data. Host path: `.../app-data/apps-privileged/d4ta-flow-home-pvc/`;
it is not backed up. `d4ta-tags-pvc` (50Gi RWO `local-apps`) is TAG5's SQLite
index (needs a real filesystem), labelled `auto-backup: "true"` with exclude
`"thumbs,previews,face-thumbs,models"`; TAG5 also runs a root init for
ownership and btrfs NOCOW.

### Static `hostpath`: shared media and the Main tree

`hostpath-main-node-media-pv` points directly at `<MAIN_PARENT_DIR>/Main/Media`
(or `MEDIA_DIR_PATH`) with `local.path` and `hostpath-main` affinity. Immich
mounts the `apps` pair at `/external` read-only; D4TA/TAG5 and FL0W mount the
`apps-privileged` pair over the same dir (TAG5 uses `subPath: Camera`). The pod
sees ordinary host dirs; Immich writes as `<MY_UID>` and the host shows
`<MY_UID>` ownership. No NFS/root_squash is involved, but UID, SELinux, and
concurrent-writer caveats apply. The Main-tree pair exposes
`<MAIN_PARENT_DIR>/Main` to FileBrowser, Syncthing, and D4TA FL0W; FileBrowser
has fixed rules excluding `Infra/state_backups` and `Infra/config` from indexing
(without `viewable: true`, unlike the configurable
`FILEBROWSER_INDEX_EXCLUDES` entries which stay viewable; accepted broad-mount
risk AR-12).

### Compose: vps0 Traefik state

`vps0`'s Traefik mounts `${COMPOSE_STATE_DIR}/traefik/acme` at `/acme` and logs
at `/var/log/traefik/`. The container sees `/acme/acme.json`; the host sees
`<INFRA_STATE_DIR>/compose_live_state/traefik/acme/acme.json` (under the
checkout owner's `~/infra_state`). `ansible/compose-host.yml` creates the bind dir owned by
`<MY_UID>` and seeds `traefik/acme/acme.json` (0600). A root-created dir breaks
writes until fixed.

---
## 5. Backups

### What gets backed up
The repo's documented contract for the scheduled **State Backups** task
(implemented in the external D4TA project) is that it discovers PVCs by
`auto-backup: "true"` (copy into the snapshot's `app-data/`) and omits paths
listed in `backup.infra/exclude` (documented as tokens/globs of rebuildable caches/runtime files, e.g.
`logs MediaCover Backups logs.db`, `cache favicons`, `metadata log`,
`model_cache backup.db`, `index-*.db index-v2`, `backups wyoming-piper-data
wyoming-whisper-data`). Both `nfs-apps` and `local-apps` PVCs are labelled in
the templates (nextcloud DB/data, Linkwarden data/DB/Meili, Immich DB,
qBittorrent config, Syncthing config, Home Assistant config, Frigate config,
Jellyfin config, Radarr/Sonarr/Prowlarr configs, FreshRSS data/extensions,
ntfy, Seerr, OpenPodSync, FMD, FMD Stats, D4TA TAG5). Charts that cannot label
an inline PVC get a separately created PVC (e.g. `seerr-config` in `arr-apps.yaml`). Also
captured:

- **DB dumps** under `db-dumps/<ns>/<pvc>/`: `postgres.dump` for Postgres,
  otherwise SQLite files. AR-20 says the daily backup finds the Postgres pod
  for each labelled PVC and runs `pg_dump` through `pods/exec`; RBAC for the
  `d4ta-flow-backup` ServiceAccount (`pods` get/list + `pods/exec` create in
  `apps-privileged`, `apps`, `base`; PVC get/list cluster-wide) lives in the
  D4TA chart and both `d4ta-backup-rbac.yaml` files.
- **Compose state** in `compose/<target>/`, restored by
  `state-restore.sh compose <srv0|vps0>` into the target's `COMPOSE_STATE_DIR`.
- **A manifest** in the snapshot directory; its schema is defined by the
  external D4TA implementation, not this repo.

### What is not backed up

- **Unlabelled PVCs.** The documented discovery mechanism is the PVC label. Unlabelled
  examples include bulk media/recordings (`jellyfin-tv`, `jellyfin-youtube`,
  `arrstack-media`, `frigate-media`), Immich library/ML cache, Prometheus/Loki,
  Authelia DB/session, Open WebUI, FileBrowser, Navidrome, Mosquitto,
  CrowdSec, and D4TA's hostPath config/ledger/WATXT claims. Bulk media,
  recordings, and rebuildable caches are deliberately left out.
- **HostPath Main-tree data** (documents, media, backups, D4TA config/ledger,
  etc.) is not copied by the PVC-label task; accepted-risk Syncthing sync
  (AR-1) moves those trees between machines.
- **Control-plane state.** K3s etcd snapshots and
  `/var/lib/rancher/k3s/server/cred/encryption-config.json` are separate
  ([Platform: K3s](../reference/platform.md#k3s-on-srv0),
  [Operations: maintenance](../reference/operations.md#maintenance)).

### Snapshot layout, retention, and FL0W's role

From [Operations: backups](../reference/operations.md#backups) and
`scripts/state-restore.sh`, snapshots are
`state_backups/snapshots/<UTC timestamp>/` with `app-data/`,
`db-dumps/<ns>/<pvc>/...`, `compose/<target>/...`, and a manifest;
`state_backups/latest` points to the newest, and the newest two are kept. The
schedule, exact copy/exclusion implementation, DB discovery, manifest schema,
and pruning code live in the **external D4TA project** (the FL0W app image/repo),
not in Infra. This repo wires the platform side: `d4ta-backup-rbac.yaml` in
`k3s-apps`/`k3s-base`, `d4ta-storage.yaml` (PVCs, labels/excludes), and the
D4TA chart (`charts/d4ta-0.1.9.tgz`). FL0W runs as root so backup tasks can read
every app PVC; it mounts the Main claims, the `INFRA_STATE_DIR` hostPath (the
chart comment says runtime state is deliberately a hostPath because SQLite's
online backup needs to create the `-shm` sidecar next to the live database),
the `state_backups` hostPath, the config claim writable for `.state`,
`task-runner-backup-pvc` at `/backup-data`, and `d4ta-flow-home-pvc` as HOME.
It sets `flow.schedules: "1"`, exposes `/flow/api/metrics` to a PodMonitor, and
has the `d4ta-flow-backup` ServiceAccount. Grafana alerts:
`D4TAScheduledTaskFailed` fires when `d4ta_jobs_task_last_run_ok` is absent or
below 1 for `State Backups`, `YTMusic.*`, or `Wine Game Saves`; `D4TATaskStale`
fires when `State Backups` or `YTMusic Downloads` is older than 48 hours
(`172800` s), or `Wine Game Saves` is older than 8 days (`691200` s).

### Syncthing replication (AR-1)
Syncthing runs on `srv0` (hostNetwork pod in `apps-privileged`, mounting Main
and `deviceSync` PVs) and on `pc`, `bigpc`, `deck` (Compose, binding host home
and extra bigpc paths). AR-1 accepts that `Main/Infra` — including `config/`
and `state_backups/` — syncs to trusted remote devices as a `sendreceive`
folder. `.stignore` contains `state_backups/restic/locks`, `*.cookies.json`,
and `*.sync-conflict*`. Syncthing is replication, **not** a snapshot
substitute: `sendreceive` propagates deletions/corruption with no versioned
history. The `.stignore` entry `state_backups/restic/locks` points at restic,
but this repo has no restic orchestration. The scheduled snapshot
implementation is external. Use dated snapshots and the restore script for
point-in-time recovery.

### Backup discovery pitfalls

- **Labels go on the PVC**, not the PV or Deployment; charts that do not label
  inline PVCs need an outer-chart PVC (Seerr is the precedent).
- **`remote-access-amneziawg-pvc`** is labelled `auto-backup: "true"` in
  `vpn.yaml`; keep that label when changing the claim.
- **Exclusion syntax is external.** Most annotations are space-separated, but
  `d4ta-tags-pvc` uses commas (`"thumbs,previews,face-thumbs,models"`); verify
  the D4TA parser rather than assuming both forms work identically.
- **Renamed/recreated PVCs** get a new dynamic dir (`<ns>/<pvc>`) and need
  labels reapplied. The hostPath D4TA config/ledger claims are unlabelled; the
  repo does not show the external task discovering hostPath claims.

---
## 6. Restore

`scripts/state-restore.sh` is the manual restore tool for D4TA state snapshots.
Run it on `srv0` with `state_backups` present (it is Syncthing-replicated).

| Command | Action |
|---|---|
| `bash scripts/state-restore.sh list` | Print snapshot directory names newest-first (alias `snapshots`). |
| `bash scripts/state-restore.sh restore [snapshot] [--live] [--yes]` | Stage the whole snapshot; with `--live`, replace `$K3S_STATE_DIR/app-data/`. |
| `bash scripts/state-restore.sh db <ns/pvc> [snapshot]` | Stage `db-dumps/<ns>/<pvc>/` and print the restore command/notes. Never changes the live DB. |
| `bash scripts/state-restore.sh compose srv0\|vps0 [snapshot] [--live] [--yes]` | Stage `compose/<target>/`; with `--live`, replace the target's `COMPOSE_STATE_DIR`. |

`[snapshot]` defaults to `latest`; otherwise it is a directory name under
`state_backups/snapshots/`.

### Staged versus `--live`
**Staged is the default and safe first step.** It runs `rsync -a` from the
snapshot into `mktemp -d` under `${TMPDIR:-/tmp}` and prints the staged
`app-data`, `db-dumps`, and `compose` paths for inspection/copying. Temp dirs
are not auto-removed, and a full snapshot copy needs space in `$TMPDIR`.

**`--live` replaces data** and asks you to type the target name unless `--yes`
is given (`app-data` for `restore`, `srv0`/`vps0` for `compose`).

- `restore --live` requires root; `common.sh` resolves `INFRA_STATE_DIR` from
  the checkout owner so root and the deploy user agree. It runs
  `rsync -a --delete "$stage/app-data/" "$K3S_STATE_DIR/app-data/"`, does
  **not** restore DB dumps or Compose state (it prints the follow-up `db`
  command), and expects apps stopped. Because of `--delete`, live `app-data/`
  entries absent from the staged snapshot are removed; inspect the staged tree
  and understand the external task's contents before running live.
- `compose srv0|vps0 --live` runs `rsync -a --delete` into `COMPOSE_STATE_DIR`.
  For `srv0` it requires root and writes to `$COMPOSE_STATE_DIR`. For `vps0` it
  requires `VPS0_HOST` (defaults to `PUBLIC_EXPOSURE_HOST` from
  `config/srv0/compose.env` via `config_env`) and an existing `SSH_KEY_FILE`
  (default `~/.ssh/id_ed25519`), then rsyncs over SSH as `VPS0_USER` (default
  `root`) to `VPS0_STATE_DIR` (default `/root/infra_state/compose_live_state`)
  with `BatchMode=yes`, `StrictHostKeyChecking=accept-new`, and `KNOWN_HOSTS`
  (default `~/.ssh/known_hosts`). Override those env vars when needed; stop
  the Compose stack first.

`db <ns/pvc>` is staging-only: if `postgres.dump` exists it prints
`pg_restore --clean --if-exists -U <user> -d <db> <stage>/postgres.dump` and
warns to verify/reset sequences; otherwise it prints SQLite paths and says to
stop the owning app before copying a SQLite file into place.

### Postgres restore drill
Stage the snapshot and restore the dump into a **scratch database, not the live
one**. For the live restore, use `pg_restore --clean --if-exists` with the
owning app stopped, then verify app startup, login, a write, and sequence
health. A stale sequence surfaces as duplicate-key errors — e.g. when
Nextcloud creates an app password or notification — because the sequence
counter lags the restored rows. Reset/verify sequences before returning to
service. For SQLite, stop the app before copying the file into place.

### Environment variables
From `scripts/common.sh` and `scripts/state-restore.sh`: `INFRA_ROOT`,
`INFRA_STATE_DIR` (default checkout owner's `~/infra_state`), `STATE_ROOT`,
`COMPOSE_STATE_DIR` (`$STATE_ROOT/compose_live_state`), `K3S_STATE_DIR`
(`$STATE_ROOT/k3s_live_state`), `STATE_BACKUP_DIR`
(`$INFRA_ROOT/state_backups`), `TMPDIR`, `SSH_KEY_FILE`, `KNOWN_HOSTS`,
`VPS0_HOST`, `VPS0_USER`, `VPS0_STATE_DIR`; `rsync` must be installed.

---
## 7. Reliability and sharp edges

- **Root under `root_squash`**: root entrypoints fail `chown` or create
  `nobody` files on `nfs-apps`. Do not add `no_root_squash` to `/exports/apps`;
  run non-root, use `local-apps` for root setup, or use a reviewed dedicated
  export. Kata virtiofsd opens shared paths as host root even for non-root
  guest processes, so writable microVM state must use one of the reviewed
  dedicated exports above.
- **`MY_UID` drift**: hostPath trees are owned by `<MY_UID>`; changing the
  deploy user or creating dirs as root breaks writes. Compare `ls -ln` on the
  host with the pod's `runAsUser`. Do not rely on `fsGroup` over NFS.
- **Existing PVs miss new StorageClass parameters**: `mountPermissions: "0777"`
  applies only to new PVs; old claim roots may be restrictive.
- **SELinux**: foreign labels/wrong MCS categories cause denials despite Unix
  permissions; shared-tree pods use `spc_t`/`s0`, backup temp pods use `s0`.
- **PV immutability/`claimRef`**: changing a `share` requires stopping the app,
  deleting/recreating the PV/PVC, and redeploying; data stays on the host path.
  Test subdirectory mounts from the CSI node pod first. `claimRef` pre-binds a
  PV to `namespace/name`; one PV binds one PVC. Sharing a tree across namespaces
  needs a second pair (media/arrstack precedent), with one writer per file.
  `Retain`/`onDelete: retain` leaves host data in place.
- **Stale NFS mounts**: after `nfs-server` restarts/moves, restart NFS client
  workloads (or reboot the node); existing `hard` mounts keep retrying the old
  endpoint even though the ClusterIP is stable, hanging pods on I/O. The server
  is single-replica/`Recreate` on `hostpath-main`; its 64-thread setting avoids
  stalls from the default 8.
- **`local-apps` vs `nfs-apps`**: SQLite/POSIX workloads belong on `local-apps`
  (WAL locking on NFS serializes transactions; `-shm`/mmap issues), shared
  multi-pod data on `nfs-apps` (RWX). `local-apps` is RWO and node-pinned; both
  live under the same host `app-data` tree. Jellyfin/Navidrome static media PVs
  omit `mountOptions` and use static class `nfs` (no StorageClass object).
- **Disk/retention/alerts**: `<INFRA_STATE_DIR>` and `state_backups/` share the
  host disk; NFS capacity fields are advisory. Alerts cover root free space
  under 15% (`FilesystemSpaceLow`), disk/memory pressure (`NodeUnhealthy`),
  `Lost`/`Pending` PVCs (`PVCProblem`), and failed/stale D4TA tasks
  (`D4TAScheduledTaskFailed`, `D4TATaskStale`: 48h for State Backups and YTMusic
  Downloads, 8 days for Wine Game Saves). Only two snapshots are kept. Never run `restore --live` with apps writing or pass `--yes` without
  inspecting the staged `app-data/` tree.
- **Syncthing trust boundary**: `.stignore` does not exclude `config/` or
  `state_backups/` (except restic locks); trusted remote devices receive
  secrets and snapshots under AR-1. After restoring `vps0` state, rerun or
  `--check` `scripts/render-vps0-authelia.sh`.

---
## 8. Inspecting live state (read-only)

Unlock kubectl with `scripts/kubeconfig-unlock.sh` in a held terminal first;
the admin kubeconfig stays root-only.

```bash
# PVC/PV bindings and backup metadata
kubectl get pvc -A; kubectl get pv; kubectl get storageclass
kubectl get pvc -A -l auto-backup=true -o json |
  jq -r '.items[] | [.metadata.namespace, .metadata.name,
    (.metadata.annotations["backup.infra/exclude"] // "")] | @tsv'
kubectl describe pvc -n <ns> <pvc>; kubectl get pv <pv> -o yaml
# NFS server / CSI
kubectl -n platform get deploy/nfs-server svc/nfs-server
kubectl -n platform get pods -l app=nfs-server
kubectl -n platform logs deploy/nfs-server --tail=100
kubectl -n platform exec deploy/nfs-server -- cat /var/lib/nfs/etab
kubectl -n platform exec deploy/nfs-server -- cat /proc/fs/nfsd/threads
kubectl -n kube-system get pods | grep -i nfs
# Pod view vs host view, mounts, disk
kubectl -n apps exec deploy/nextcloud -c postgresql -- df -h /var/lib/postgresql/data
kubectl -n apps exec deploy/nextcloud -c postgresql -- ls -ln /var/lib/postgresql/data
ls -ln <INFRA_STATE_DIR>/k3s_live_state/app-data/<ns>/<pvc>
findmnt -t nfs,nfs4; df -h / <INFRA_STATE_DIR> <MAIN_PARENT_DIR>
# Snapshots (metadata/listing only) and remote Compose state
bash scripts/state-restore.sh list; readlink -f state_backups/latest
ls -la state_backups/ state_backups/latest
du -sh state_backups/snapshots/*   # can be slow on large trees
ssh root@<VPS0_HOST> 'du -sh /root/infra_state/compose_live_state'
```

Also check Grafana alert rules/contact points and FL0W logs/metrics for State
Backups (e.g. `kubectl -n apps-privileged logs deploy/d4ta-flow --tail=100`);
Compose targets use `docker compose ... ps` or `config --format yaml` with
deploy flags.

---
## 9. Checklist after storage changes

1. **Binding**: new/changed PVCs are `Bound`, not `Pending`/`Lost`; PVs show
   expected `claimRef`/`volumeName`; no stale `Released` PV was reused.
2. **Mounts**: pod is running, the mount path exists, and host location matches
   the expected tree for its class.
3. **Ownership**: test a write as the app's real UID and check `ls -ln` on the
   host; root entrypoints use a reviewed `no_root_squash` export or local disk;
   fixed-UID microVM workloads use a reviewed `root_squash,anonuid/anongid`
   export. Test a pod restart after writing to catch open-time permission bugs.
4. **NFS**: clients remain `<LAN_CIDR>` + `10.42.0.0/16`; `/exports/apps` stays
   `root_squash`; server/static PVs remain on `hostpath-main`; the stable
   `nfs-server.base.svc.cluster.local` alias is intact. After a share change,
   stop the app, recreate PV/PVC, redeploy, and test subdirectory mounts first.
5. **Stale clients**: after an NFS server restart, restart affected workloads
   or the node if I/O hangs.
6. **Backups**: new stateful PVCs carry `auto-backup: "true"`; rebuildable
   caches are excluded without hiding user data; verify the next State Backups
   run, snapshot contents, `latest`, and alerts. Do not trust label comments
   alone (see `remote-access-amneziawg-pvc`).
7. **Capacity/restore drill**: check root disk free and snapshot growth (sizes
   advisory; two snapshots kept), and after schema/data changes stage a
   snapshot and rehearse a scratch-DB restore plus sequence check.
8. **Compose**: rerun `ansible/compose-host.yml` (or `k3s-host.yml` on srv0) after adding bind dirs or secret
   mounts; verify `<MY_UID>` ownership; stop the stack before live restore.

---
## 10. Where the moving parts live

| Concern | File |
|---|---|
| NFS CSI class/driver/snapshot sidecar | `targets/srv0/k3s-base/templates/csi-driver-nfs.yaml` |
| `local-apps` provisioner | `targets/srv0/k3s-base/templates/local-apps.yaml` |
| Static Main-tree/media PV/PVCs | `targets/srv0/k3s-base/templates/host-volumes.yaml` |
| NFS server Deployment/exports/alias/policy | `targets/srv0/k3s-base/templates/nfs-server.yaml` |
| NFS server image/entrypoint/build | `targets/srv0/k3s-base/nfs-server-src/` |
| Path helpers | `targets/srv0/k3s-common/templates/_paths.tpl` |
| D4TA PVCs/labels/excludes, backup RBAC | `targets/srv0/k3s-apps/templates/d4ta-storage.yaml`, `targets/srv0/{k3s-apps,k3s-base}/templates/d4ta-backup-rbac.yaml` |
| Dedicated NFS exception PV/PVCs | `targets/srv0/k3s-apps/templates/{nextcloud,linkwarden,simple-apps}.yaml`, `targets/srv0/k3s-base/templates/vpn.yaml` |
| Arrstack/media/static media PVs | `targets/srv0/k3s-apps/templates/{qbittorrent,jellyfin,navidrome}.yaml` |
| Other labels/excludes/mounts | `targets/srv0/k3s-base/templates/{ntfy,authelia}.yaml`, `targets/srv0/k3s-apps/templates/*.yaml` |
| D4TA chart (FL0W/RBAC/schedules/mounts) | `targets/srv0/k3s-apps/charts/d4ta-0.1.9.tgz` |
| Config template comments/paths | `targets/srv0/config_template/values.yaml` |
| Restore/env/prereqs/UID scripts | `scripts/{state-restore,common,prereqs,init-config}.sh` |
| K3s node labels | `ansible/roles/k3s_host` |
| Storage/backup alerts | `targets/srv0/k3s-base/files/alerting/grafana-rules.yaml` |
| Syncthing ignore/Compose services | `.stignore`, `targets/{pc,bigpc,deck}/compose/compose.yaml` |
| Compose state bind mounts | `targets/vps0/compose/compose.yaml`, `targets/{bigpc,rpi}/compose/compose.yaml` |
| Design docs | `docs/reference/platform.md#storage`, `docs/reference/operations.md#backups`, `docs/reference/apps.md`, `docs/reference/security.md`, `docs/deep-dives/remote-access-vpn.md` |
