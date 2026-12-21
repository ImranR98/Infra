# 0007 — One `edge.routes` map, exact-SAN TLS, and Traefik CRDs

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

Earlier srv0 routing used Gateway API plus separate hostname lists for public
and private certificates/routes. Traefik-specific middleware behavior
(Authelia forward-auth, CrowdSec, geoblock, rate limits) did not map cleanly to
Gateway filters, and the Gateway provider forced broad RBAC (see decision
0006). Gateway also made route/SAN drift easy to introduce.

## Decision

- `edge.routes` in `targets/srv0/chart/values.yaml` is the single srv0 hostname
  inventory. It generates exact-SAN `edge-tls` certificate SANs, one
  `IngressRoute` per host, and `ExternalName` aliases in `edge`.
- Use Traefik `IngressRoute`/`Middleware`; no Gateway/HTTPRoute and no per-app
  route files or certificates.
- Public routes attach both secure listeners; `exposure: private` attaches only
  `websecure` and prepends `private-access`; path rules can set `private: true`.
- One exact-SAN certificate via cert-manager HTTP-01; the solver Ingress lives
  in `edge`.
- Traefik CRD lifecycle: the upstream chart's `crds/` installs them on first
  install, but Helm does not upgrade CRDs. Keep no CRD copy; use
  `scripts/apply-traefik-crds.sh` (renders the pinned version, applies only CRDs
  server-side) before first install and every chart bump.

## Why / lesson

Traefik-native routes express the required middleware chain directly, and a
single map prevents public/private hostname lists and SANs from diverging.
The CRD lesson is operational: upgrading the chart does not upgrade CRDs, so
without an explicit helper a future chart version can fail or drift.

## Consequences

Changing a hostname means editing one map and deploying; a new SAN issues on
the next deploy. Dropping Gateway makes a future migration a deliberate project
rather than a config toggle.

## Revisit trigger

Gateway API support covers the required middleware chain and namespaced Secret
model, or multiple teams need standard HTTPRoute ownership.

## References

[Guide: Edge, TLS, and auth](../guide/06-edge-tls-and-auth.md) ·
[Edge reference](../reference/edge.md) ·
Commits `96f8bb9c`, `74d05164`, `299c2417`
