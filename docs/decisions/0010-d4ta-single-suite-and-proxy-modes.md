# 0010 — D4TA stays one suite; proxy modes by module

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

D4TA is a personal-data suite with several modules (FL0W tasks/backups, TAG5
web-push, planner, watxt, home dashboard). Splitting modules into separate hosts
and deployments would multiply auth routes and deployment names without a real
ownership boundary. Modules also have very different network behavior: some
fetch known metadata, FL0W lets users configure arbitrary URLs, and TAG5's
Node web-push uses `https.request`, ignoring `NODE_USE_ENV_PROXY`.

## Decision

- D4TA remains one suite, one chart, one hostname (`data.<SERVICES_DOMAIN>`), and
  one private config checkout. Route comes from `edge.routes.data`; keep
  `d4ta.ingress.enabled: false` (`d4ta.ingress.host` still feeds `PUBLIC_URL`).
- Run it in `apps-privileged`; keep `d4ta.namespace` synced with the platform
  namespace config.
- Proxy modes: `home`, `dscpln`, `watxt` = **strict** (`:3128`); `flow` =
  **broad** (`:3129`); `tags` = **direct** because its client ignores proxy env.
- The srv0 chart renders proxy env ConfigMaps; the D4TA dependency consumes them.

## Why / lesson

The suite's modules share state/UI and do not justify separate hosts. Proxy mode
must follow what each module actually does: putting arbitrary-URL fetch on the
strict allowlist breaks it; putting metadata-only modules on the broad listener
widens egress unnecessarily; forcing a proxy on a client that ignores it leaves
it silently direct, so recording that mode is honest.

## Consequences

The D4TA chart exposes `strict`/`broad`/empty proxy values and depends on srv0
names/acls; changes must be coordinated with the chart values and egress ACLs.
The FL0W upload path has a scoped AppSec exemption for large JSON bodies.

## Revisit trigger

TAG5 supports a proxy agent, a module gains a different trust boundary, or
modules genuinely become independently owned.

## References

[Apps reference: D4TA](../reference/apps.md#d4ta-multi-module-suite) ·
[Network reference](../reference/network.md#egress-proxy) ·
`targets/srv0/chart/values.yaml` (`d4ta.proxy`)
