# 0017 — Static 1280 MTU and deliberate tunnel/VPN notifications

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

Public traffic reaches `srv0` through the public-exposure WireGuard tunnel and
the user VPN is nested inside it. Path overhead and encapsulation reduce the
usable packet size; raising MTU without measuring caused large-response stalls.
Tunnel/VPN outages also need to reach an operator even when the cluster or
self-hosted ntfy is down.

## Decision

- Pin MTU 1280 on the public-exposure hub and srv0 client configs
  (`scripts/public-exposure-keygen.sh`). The inner AmneziaWG VPN uses MTU 1120
  (1280 minus 160 bytes of AmneziaWG obfuscation/padding overhead). TCP MSS
  clamping is installed by the public-exposure scripts; the inner VPN script
  does not add one. Preboot peer config currently has no explicit MTU line and
  must be checked separately if MTU assumptions change.
- Keep the public-exposure path watchdog and VPN connection notifications. Do
  not raise MTU without re-measuring.
- Preboot alerts go to the public `ntfy.sh` fallback topic because srv0's
  self-hosted ntfy is down before boot; the external Uptime Kuma watchdog covers
  srv0 alerting outages.

## Why / lesson

MTU and watchdog behavior were learned from real path/encapsulation and
flapping issues; they are operational requirements, not tuning preferences. A
notification path that depends entirely on the host being monitored fails in
exactly the outage it should report, hence the fallback topic and external
watchdog.

## Consequences

Large-packet performance is bounded by 1280/1120; changing either requires
measurement and coordinated config changes, including re-fetching client
profiles after an inner MTU change. The public fallback topic is
readable by anyone who knows its name; keep it scoped to preboot/edge-down
notifications.

## Revisit trigger

The upstream path changes enough to re-measure MTU, the tunnel topology
changes, or the preboot peer needs a defined MTU policy.

## References

[Guide: Tunnels and remote access](../guide/05-tunnels-and-remote-access.md) ·
[Access reference](../reference/access.md) ·
`scripts/public-exposure-keygen.sh`, `scripts/preboot.sh`
