# 0006 — Dedicated `edge` namespace and namespaced Traefik

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

The earlier srv0 setup used the K3s Traefik addon with the Gateway API provider.
That provider required a **ClusterRole with cluster-wide Secret read** (AR-6).
Scoping attempts failed:

- `rbac.namespaced` was not supported with the Gateway provider;
- limiting the Gateway provider to `base` broke cross-namespace Services in
  `apps`;
- even moving TLS to a file-mounted certificate did not stop cluster-wide
  Secret informers, so the broad RBAC could not be removed.

Traefik needed access only to its own routes/resources and to app Services, not
to application Secrets.

## Decision

- Disable the K3s Traefik addon and the Gateway API provider on srv0.
- Install Traefik in a dedicated **`edge` namespace** with `rbac.namespaced:
  true` (one Role/RoleBinding, no ClusterRole).
- Restrict the CRD and Ingress providers to `namespaces: [edge]` and reach app
  Services through `ExternalName` aliases generated in `edge`.
- Keep `edge-tls`, edge Middlewares/IngressRoutes, rate limits, and the HTTP-01
  solver Ingress in `edge`. Application Secrets and non-cert workloads do not
  belong there.
- Initially routing was split into a separate `srv0-edge` release; the later
  single-chart consolidation kept the namespace because the RBAC boundary
  depends on it.

## Why / lesson

The namespace is what makes the scoping enforceable. If routing objects or
certificates lived in `base`/`kube-system`, the providers would have to watch
that namespace and regain Secret-informer reach. Residual risk **AR-16**:
Traefik can read Secrets in `edge` (only `edge-tls` and temporary cert-manager
material; validation rejects application Secrets). This replaced the much
broader cluster-wide-role risk AR-6.

## Consequences

Routes must use services in `edge` (ExternalName aliases to the real Services),
and adding a route goes through the central generator in the chart. Moving
Traefik/resources out of `edge` or re-enabling Gateway reopens the Secret-read
issue.

## Revisit trigger

Traefik upstream supports per-namespace Gateway Secret access, or a design
removes the need for edge-namespace Secret informers without widening RBAC.

## References

`targets/srv0/chart/templates/base/network/traefik.yaml` ·
`targets/srv0/chart/templates/base/cluster/namespaces.yaml` ·
[Security AR-16](../reference/security.md#accepted-risks) ·
Commits `96f8bb9c`, `74d05164`, `4c236acd`
