# 0020 — OpenCode sandbox microVM with edge exposure

**Status:** Accepted · **Recorded:** 2026-12-23

## Context

A persistent, mutable OpenCode environment is useful for coding agents, but
Kata microVMs discard their root filesystem on restart. The sandbox also needs
package installation (preferably persistent Homebrew, with transient apt
fallback), access to the host's OpenCode configuration, and mobile/web pairing
from outside the house.

OpenTunnel's relay requires DNS-01 wildcard certificates (and a DNS API token),
which we do not want. OpenCode V2 supports pairing links for an external URL
(`opencode pair --url`) and reverse proxies that forward API, SSE, and
WebSockets, so the normal edge can expose it without a relay.

## Decision

- Run OpenCode as a single-replica native Deployment in `apps-privileged` with
  `runtimeClassName: kata-qemu-runtime-rs`. The root filesystem is writable but
  ephemeral; `opencode-home-pvc` (`local-apps`, auto-backup) at
  `/home/codespace/persist` holds OpenCode data, sessions, workspace, and the
  runtime-installed binary; `opencode-brew-pvc` (`local-apps`) holds
  `/home/linuxbrew/.linuxbrew`. The image is the pinned full Ubuntu
  devcontainer image (`mcr.microsoft.com/devcontainers/universal`) with no
  custom Dockerfile; the startup script installs/updates OpenCode from the
  official glibc installer and bootstraps Homebrew into its PVC on every start.
- Run as UID 1000 with passwordless sudo inside the guest for transient apt
  packages. The pod is not privileged and has no hostPath/hostNetwork/hostPort/
  device integration; it keeps `allowPrivilegeEscalation: true` and only the
  capabilities required by sudo/apt. This is a deliberate exception to the
  native app security baseline, justified by the microVM boundary.
- Keep OpenCode configuration and provider credentials container-local on the
  home PVC (`~/.config/opencode` and `~/.local/share/opencode`); the sandbox is
  configured separately from the host and shares no config or credential
  files with it (no NFS export, copies, or symlinks).
- Bind-mount a ConfigMap at `/etc/opencode` with a system `opencode.json`
  `instructions` entry for container-only guidance: rootfs/apt are ephemeral,
  prefer persistent Homebrew, keep work under `$HOME`, and configure this
  sandbox's providers separately from the host.
- Expose the server at `oc.<platform.domain>` through the existing
  vps0→WG→srv0 Traefik edge. Authelia forward-auth protects web UI paths;
  `/api`, `/auth`, and `/openapi.json` bypass Authelia so CLI/mobile pairing
  and API traffic work, while OpenCode's own password/session auth protects
  the API. Pair with `opencode pair --url https://oc.<platform.domain>`; the
  password is a Helm-generated Secret persisted via `lookup`. No OpenTunnel
  relay, DNS-01, or Cloudflare API token.

## Why / lesson

The VM boundary isolates host sudo and transient apt changes, while volumes
carry mutable state. Splitting the edge route by path lets the browser UI get
Authelia without breaking the mobile app's pairing/API flow; the API remains an
OpenCode-authenticated public endpoint, not an Authelia-protected one. Keeping
config/credentials container-local avoids exposing host-executed plugins or
credentials to the writable sandbox and avoids concurrent state sharing.

## Consequences

OpenCode is a publicly reachable agent endpoint; its API/pairing paths rely on
the strong stable OpenCode password and edge CrowdSec/geoblock, while the UI
also requires Authelia. Falco cannot see guest syscalls, and guest root/sudo is
contained by the VM boundary. The sandbox and host must each configure their
own providers/credentials. A password rotation signs out all paired clients.

## Revisit trigger

OpenCode supports OIDC/Authelia on API/mobile pairing without path exclusions,
the sandbox no longer needs guest sudo, or a non-DNS-01 relay/certificate mode
becomes available.

## References

[Storage reference](../reference/storage.md) ·
[Apps reference](../reference/apps.md#opencode-sandbox) ·
[Security AR-23](../reference/security.md#accepted-risks) ·
[Decision 0011](0011-storage-ownership-and-nfs-exceptions.md) ·
[Decision 0012](0012-kata-microvm-boundary.md)
