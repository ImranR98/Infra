# 0012 — Kata microVM boundary for selected apps

**Status:** Amended by [0025](0025-extend-microvm-boundary-authelia-cert-manager.md) · **Recorded:** 2026-12-21

## Context

Most apps run as ordinary containers, but selected user-facing apps benefit
from a stronger VM boundary. Some workloads cannot use a microVM without
losing required host access (GPU/VAAPI device nodes, hostPath, hostNetwork,
host services) or because upstream charts cannot set a RuntimeClass.

## Decision

- Run selected user-facing apps and their bundled databases/services in Kata
  Containers microVMs (`kata-qemu-runtime-rs`): Linkwarden, Nextcloud,
  Open WebUI, arr-stack, `fmd`, FreshRSS, Navidrome, Opsync, tvtrack, the Immich
  API server, ntfy, and the persistent OpenCode sandbox (decision 0020).
- Keep GPU/host-dependent/host-network workloads on runc: Jellyfin, Immich GPU
  worker/ML, FileBrowser/D4TA, qBittorrent, Syncthing, Authelia, and hardware
  workloads.
- Install Kata via pinned `kata-deploy` stages as privileged one-shot Jobs
  (`spc_t`) without loading a host SELinux module or relabeling host paths.
  VMM/virtiofsd use stock `container_kvm_t`; guest SELinux stays at Kata's
  default (disabled).

## Why / lesson

The VM boundary is the isolation control, but it changes observability and
storage semantics: host eBPF Falco does not see guest syscalls, and `virtiofsd`
opens shared files as host root, forcing dedicated mapped NFS exports (decision
0011). Validation covers native microVM pods; pods declared inside HelmChart
values (Immich API) are verified after rollout. A merged `KATA_VERSION` bump is
inert until the runtime is reinstalled on the node.

## Consequences

More per-pod overhead and a separate runtime update step. Accepted risk AR-22
records Falco blindness, guest SELinux, and the NFS export exceptions.

## Revisit trigger

Falco gains microVM coverage, an app no longer needs the VM boundary, or a new
workload needs host devices/host networking (keep it on runc).

## References

[Platform reference: MicroVM runtime](../reference/platform.md#microvm-runtime) ·
[Security AR-22](../reference/security.md#accepted-risks) ·
[Storage decision 0011](0011-storage-ownership-and-nfs-exceptions.md)
