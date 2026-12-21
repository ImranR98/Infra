# 0003 — Gitignored configuration and secrets

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

Real deployment values include domains, UIDs, paths, and secrets. An encrypted
secrets workflow was considered and explicitly rejected for now; it would add
a second source of truth and key management process.

## Decision

- Real values/secrets stay in gitignored `config/` and target Compose env files.
  Committed `config_template/` files are copied into `config/` and filled.
- `targets/srv0/config_template/values.yaml` owns every deployment-configurable
  key for the single `srv0` release; chart `values.yaml` holds only committed
  structure.
- Secrets are rendered into Kubernetes Secrets by the outer chart and referenced
  with `valueFrom.secretKeyRef` or mounted; never placed in HelmChart
  `valuesContent` (readable as an ordinary resource).
- Reading `config/` requires explicit, section-scoped consent; commands should
  read only the needed section.
- Known exception: Authelia's `jwksKey` is embedded in its HelmChart
  `valuesContent` because that chart has no external-secret path; this is
  visible and tracked, not a pattern to copy. AR-17 accepts rendered Secret
  values in the Helm release Secret to keep raw `helm upgrade`.

## Why / lesson

One split avoids a second configuration source and key-management workflow. The
tradeoff is that a few secrets necessarily appear in Helm release/values
storage; that access is kept narrow and recorded instead of hidden.

## Revisit trigger

Multiple deployers need shared encrypted values, or secret rotation must be
auditable from Git; evaluate SOPS/age then. Revisit the Authelia JWKS exception
when its chart supports secret references.

## References

[Guide: Repo, config, and deploy](../guide/01-repo-config-and-deploy.md) ·
[Security reference AR-17](../reference/security.md#accepted-risks) ·
`AGENTS.md`
