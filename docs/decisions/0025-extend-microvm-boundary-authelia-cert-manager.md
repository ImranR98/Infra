# 0025 — Extend the microVM boundary to cert-manager and Authelia

**Status:** Accepted · **Recorded:** 2026-12-28

## Context

Decision 0012 kept Authelia and cert-manager on runc. Both are high-value
control-plane services: cert-manager has cluster-wide secret/PKI access, and
Authelia is the authentication and OIDC root of trust. Neither needs host
devices, host networking or hostPath storage, so the VM boundary is worth the
extra overhead. Falco cannot see guest syscalls, so this deliberately expands
the AR-22 blind spot.

## Decision

- Set the cert-manager chart's `global.runtimeClassName` and
  `acmesolver.runtimeClassName` to `kata-qemu-runtime-rs`, covering the
  controller, webhook, cainjector, startup check and HTTP01 solver pods.
- Replace the upstream Authelia HelmChart with a native Deployment, Service
  and ConfigMap in `targets/srv0/chart/templates/base/security/authelia/`.
  The Deployment keeps the Authelia/PostgreSQL/Redis pod together and adds
  `runtimeClassName: kata-qemu-runtime-rs`.
- Keep Authelia's generated session/reset secrets in a native
  `authelia-internal` Secret that reuses existing values on upgrades via Helm
  lookup. The old chart's `authelia` Secret data can be copied into it during
  migration to preserve sessions.
- Move Authelia's PostgreSQL and Redis PVCs to `local-apps` RWO
  (`authelia-db-local-pvc`, `authelia-session-local-pvc`). This avoids adding
  two mapped NFS exports; a single-replica pod does not need RWX.
- Remove the Authelia chart's Helm 4 remote `$ref` workaround.

## Why / lesson

The native Authelia manifest is modest (one pod with three containers), and
removing the chart eliminates a version-sensitive chart workaround. The tradeoff
is that the final `configuration.yaml` is now owned in Git and must be kept
compatible with Authelia upgrades; the chart's schema rendering and external
secret-name translation are no longer available. Keeping PostgreSQL/Redis in
the same microVM also puts the auth data store behind the same boundary.

## Consequences

- cert-manager pods and Authelia now lose host eBPF Falco syscall visibility;
  AR-22 covers the expanded guest set.
- Authelia's DB/session state moves from RWX NFS to local disk on the node.
  Migration should copy the existing data before cutover; old chart-owned
  ConfigMap/Deployment/Service names conflict until the old HelmChart is
  removed.
- The Authelia ConfigMap still embeds `jwksKey` from configuration values
  because upstream Authelia has no external-secret path for it (AR-17).
- The old upstream-chart pin and its Renovate/image tracking paths are removed;
  the native image reference must stay digest-pinned and Renovate-tracked.

## Revisit trigger

Authelia or cert-manager needs a host device/hostPath, the native Authelia
config becomes unmaintainable across upgrades, or Falco gains guest syscall
coverage.

## References

[Platform reference](../reference/platform.md) ·
[Security AR-22](../reference/security.md#accepted-risks) ·
[Decision 0012](0012-kata-microvm-boundary.md)
