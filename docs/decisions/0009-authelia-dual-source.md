# 0009 — Authelia access control is dual-source

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

Authelia protects both edges. Some policy is structural (which routes bypass
auth, catch-all deny, OIDC client contracts) and should be reviewable with the
charts; other policy is personal (which users/groups may reach which apps) and
must not be committed.

## Decision

- Structural bypasses, catch-all rules, and OIDC clients stay in charts.
- Personal users/groups and deployment access rules live in gitignored config
  (`config/srv0/values.yaml` for srv0; `config/vps0/authelia/` rendered by
  `targets/vps0/authelia/render.sh` for vps0).
- No personal group names in charts.
- Apps that already authenticate with HTTP Basic Auth on the same
  `Authorization` header do not get Authelia forward-auth; use app-native auth
  or OIDC instead. OIDC apps use Authelia as provider (Nextcloud seeding, Immich,
  Open WebUI role mapping, etc.).

## Why / lesson

Keeping private identity data out of Git while structural security policy stays
code-reviewed gives both privacy and reviewability. Mixing forward-auth with
Basic Auth caused auth conflicts; separating auth styles avoids the class of
bug.

## Consequences

Changing personal access requires editing config and deploying/rendering.
Structural route changes are reviewed via charts/validation. Public apps that
use their own auth instead of forward-auth are accepted risk AR-14.

## Revisit trigger

A different identity provider replaces Authelia, or multiple users need
self-service access management outside Git config.

## References

[Guide: Edge, TLS, and auth](../guide/06-edge-tls-and-auth.md) ·
[Security reference AR-14](../reference/security.md#accepted-risks)
