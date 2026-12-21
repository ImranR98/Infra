# 0002 — Local push deployment, no GitOps

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

Deployment failures came from manually repeating multiple Helm commands and
from K3s `HelmChart` custom resources installing asynchronously. Several earlier
experiments added extra deployment layers (Helmfile, separate release graphs)
and were removed when they increased operational surface for a small homelab.

## Decision

- The committed checkout plus gitignored config is the deployment source of
  truth. Deploy with explicit `helm upgrade --install srv0 ...` on `srv0` and
  `systemctl restart infra-compose.service` on Compose targets.
- No in-cluster Git polling, Argo CD, or Flux. GitHub is the shared remote, CI,
  and Renovate service only.
- There is one `srv0` Helm release/chart (consolidated from earlier
  base/apps/edge charts); async upstream charts remain `HelmChart` CRs.
- Deployment is not complete until HelmCharts, rollouts across all workload
  namespaces, pods, `/readyz`, and Warning events are checked.

## Why / lesson

A local push path keeps the cluster independent of a remote Git service and
removes an extra controller. The important lesson was that **`helm upgrade`
success is not rollout success**: K3s's helm-controller installs HelmChart CRs
asynchronously, so verification must be explicit in the runbook and agent
workflow.

## Consequences

Operators need access to a checkout and kubeconfig on the target (temporary
unlock for user sessions). No automatic drift reconciliation exists; the
verification steps catch failed async installs.

## Revisit trigger

Multiple operators need concurrent deployments or continuous reconciliation
from Git. A GitOps controller could then be added without changing chart
ownership.

## References

[Guide: Repo, config, and deploy](../guide/01-repo-config-and-deploy.md) ·
[Deploy and verify](../how-to/deploy.md)
