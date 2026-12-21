# 0015 — No broad Secret-reading controllers

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

Several platform components default to cluster-wide or namespace-wide Secret
watching: the Traefik Gateway provider (decision 0006), the Alloy operator, and
a namespace-wide Reloader for CrowdSec certificates. Each would give a
non-app component read access to unrelated application Secrets.

## Decision

- **Traefik:** dedicated `edge` namespace, namespaced RBAC, `edge`-only CRD and
  Ingress providers; no ClusterRole (decision 0006).
- **Alloy:** disable the Alloy operator and run two static upstream `alloy`
  DaemonSets consuming generated ConfigMaps, sharing `srv0-alloy` with a
  discovery-only ClusterRole (no Secrets, no RBAC writes) and a config-reloader
  sidecar.
- **CrowdSec:** certificate rotation uses a dedicated CronJob whose Role can
  read only the cert Secrets and patch only the CrowdSec workloads. A
  namespace-wide Reloader was rejected because its controller must list/watch
  all Secrets in `base`.
- **Logtfy:** scoped Kubernetes API RBAC for pod logs only, not Secret reads.

## Why / lesson

Observability and security controllers run with high trust but rarely need
application Secret data. Prefer static configs/reloaders and narrowly scoped
roles over convenience controllers that watch everything. The cost is more
explicit wiring and a versioned ConfigMap flow, which validation and checks
cover.

## Consequences

Alloy config changes arrive through the k8s-monitoring chart ConfigMaps and
config-reloader; a k8s-monitoring/Alloy upgrade must be checked for RBAC drift
(AR-7). CrowdSec cert rotation has a small custom Role/CronJob to maintain;
Traefik's residual edge-only Secret read is AR-16.

## Revisit trigger

Upstream adds namespace-scoped Secret access for these controllers, or a new
controller requires cluster-wide Secret watch (do not accept without review).

## References

[Guide: Observability and alerting](../guide/07-observability-and-alerting.md) ·
[Security AR-7/AR-16](../reference/security.md#accepted-risks) ·
[decision 0006](0006-edge-namespace-and-namespaced-traefik.md)
