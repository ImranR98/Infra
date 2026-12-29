# 0026 — Prometheus and FileBrowser in microVMs; mapped Main export

**Status:** Accepted · **Recorded:** 2026-12-29

## Context

Prometheus is the last high-value internal service that can move into Kata with
a chart values change. FileBrowser remained on runc because its Main-tree local
PV carries SELinux labels (`container_file_t:s0:c0.c1023`) and the pod used
`spc_t`, which Kata does not allow. FileBrowser is internet-facing behind
Authelia and has broad Main access, so it is worth isolating.

## Decision

- Set `server.runtimeClassName: kata-qemu-runtime-rs` for the Prometheus chart.
- Move FileBrowser to `kata-qemu-runtime-rs`, remove its `spc_t` pod context and
  remove the `fix-perms` init container (the local-apps SQLite/cache PVC is
  already owned by UID 1000 and its root directory mode is 0777).
- Replace FileBrowser's host local-Main PV claim with a dedicated static NFS PV
  over a new mapped export `filebrowser-main`:
  - `rw,fsid=42,no_subtree_check,insecure,root_squash,anonuid=1000,anongid=1000`
  - source: `platform.paths.mainParent/Main`
  - same LAN + pod-CIDR client restriction as every other export.
- Keep FileBrowser's SQLite/cache state on its existing `local-apps` PVC.
- Extend the NFS server template to mount a `root: main` host source.

## Why / lesson

The mapped NFS export gives the Kata guest a uniform view of the Main tree with
UID 1000 mapping, avoiding host SELinux relabeling and `spc_t`. The data is not
copied, so host, Syncthing and D4TA keep sharing the same tree.

This intentionally widens the approved shared-storage exceptions: `Main`
(including `Infra/config` and `Infra/state_backups`, though FileBrowser's config
hides them from its UI) is now reachable through a dedicated NFS export by the
CSI node mount path. NFS clients remain restricted to LAN + pod CIDR, but this
is broader than the previous per-app data exports and must be re-reviewed if
the export scope or client policy changes.

## Consequences

- FileBrowser and Prometheus lose host eBPF Falco syscall visibility (AR-22).
- FileBrowser still has broad Main read/write access by design (AR-12); the VM
  boundary protects the host kernel and confines the app.
- `filebrowser-main` is the seventh mapped fixed-UID microVM export; update the
  `AGENTS.md` storage rule and storage/security references with it.
- Prometheus runs its TSDB on the existing `local-apps` PVC in a microVM; its
  QEMU/virtiofsd overhead is host memory outside normal pod usage and should be
  watched alongside node availability.
- No SELinux relabeling is expected: NFS uses mount-level context and the NFS
  server mounts Main as a privileged pod without pod-level SELinux options.

## Revisit trigger

FileBrowser no longer needs broad Main access, the NFS export can be narrowed
to curated top-level directories, or Prometheus microVM overhead becomes a
memory bottleneck.

## References

[Storage reference](../reference/storage.md) ·
[Security AR-12/AR-22](../reference/security.md#accepted-risks) ·
[Decision 0011](0011-storage-ownership-and-nfs-exceptions.md) ·
[Decision 0025](0025-extend-microvm-boundary-authelia-cert-manager.md)
