# 0005 — Two Traefik edges

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

`vps0` owns the public IP and terminates TLS for public apps. The private home
server has no stable public inbound address and must keep working for LAN/VPN
clients even if the VPS or its edge changes. A single reverse proxy would make
public and private policy depend on one host.

## Decision

- `vps0` runs Traefik for its own apps, with ACME via TLS-ALPN-01 and its own
  Authelia/CrowdSec/geoblock stack. It passes `home.*` TLS **through raw** to
  `srv0` using the public-exposure WireGuard tunnel and PROXY protocol.
- `srv0` runs its own Traefik edge, owns `edge-tls` and `home.*` routing, and
  applies its own security stack. LAN/VPN clients reach it directly on `:443`;
  public tunnel traffic enters only `websecure-proxy` from `10.99.0.1`.
- Each edge has its own Authelia and CrowdSec; neither depends on the other's
  auth state.

## Why / lesson

Duplicating the edge is deliberate: a compromise or change at the public VPS
does not give access to decrypted private traffic, and private LAN/VPN access
stays independently defensible. Raw passthrough ensures srv0 still terminates
TLS and owns its certificate and policy.

## Consequences

Two Traefik configurations and two auth/security stacks must be maintained.
`home.*` certificates and HTTP-01 challenges traverse the vps0→srv0 path.

## Revisit trigger

A single edge can satisfy both public and private policy without weakening
independent failure/security boundaries, or the tunnel/topology changes.

## References

[Guide: Edge, TLS, and auth](../guide/06-edge-tls-and-auth.md) ·
[Edge reference](../reference/edge.md)
