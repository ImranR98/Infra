# 0011 — Storage ownership and NFS exceptions

**Status:** Amended by [0026](0026-filebrowser-prometheus-microvms.md) · **Recorded:** 2026-12-21

## Context

The homelab keeps shared app data on an in-cluster NFS server and host-owned
data on static `hostpath` PVs. An earlier permissive model used broad
`no_root_squash` and wildcard clients. Tightening it exposed real constraints:
root entrypoints cannot chown files under `root_squash`; Kata's `virtiofsd`
opens shared files as host root even for non-root guests; SQLite locking is
unsafe on NFS; and `mountPermissions` on the StorageClass only affects newly
provisioned claims.

## Decision

- Default `nfs-apps` share `/exports/apps` uses `root_squash`; clients are
  narrowed to LAN CIDR + pod CIDR, never `*`.
- Keep dedicated per-app exports only where needed: five
  `no_root_squash` exports for root-running entrypoints, and six mapped
  `root_squash,anonuid/anongid` exports for fixed-UID microVM data (Postgres
  999; arr media, Immich library/read-only external media, tvtrack 1000).
  Open WebUI Pipelines moved to bigpc Compose (decision 0019), so its
  `open-webui-pipelines` export was removed.
- Use `local-apps` for SQLite/POSIX workloads (D4TA FL0W HOME, TAG5); static
  `hostpath`/`nfs` PVs pin host-owned Main-tree/media data.
- tvtrack is the documented SQLite-on-NFS exception: dedicated mapped export,
  rollback-journal mode (`SQLITE_JOURNAL_MODE=DELETE`), one replica, UID 1000.
- New dynamic `nfs-apps` claims get `mountPermissions: "0777"` from the
  StorageClass; existing/static PVs may not.

## Why / lesson

The first broad model was too permissive, but simply flipping everything to
`root_squash` broke real mounts and chowns. The durable rule is a safe default
plus small, reviewed, per-PVC exceptions with explicit ownership mappings; add
no new export without reviewing the entrypoint and updating security notes.

## Consequences

Adding a root-entrypoint or microVM app may require a dedicated export and
security review. Storage tables must be checked against actual PV/PVC templates;
ownership depends on `platform.uid` staying stable.

## Revisit trigger

An app removes its root chowns/entrypoint, a multi-node NFS topology replaces
the single server, or SQLite-on-NFS support becomes reliable.

## References

[Storage reference](../reference/storage.md) ·
[Security AR-22](../reference/security.md#accepted-risks) ·
`AGENTS.md`
