# 0001 — Local push deployment

## Decision

The local committed checkout is the deployment source of truth. `srv0` is
deployed from a clean checkout with Helmfile (`scripts/deploy.sh`), which
validates the repo, applies the release graph, waits for health, and records
the Git revision in the `srv0-deploy-info` ConfigMap. Compose targets converge
from the same checkout through Ansible.

No in-cluster Git polling, remote Git source, Argo CD or Flux is used. GitHub
remains only the shared remote and Renovate's PR service.

## Why

Most deployment failures came from manually repeating multiple Helm commands
and asynchronous K3s `HelmChart` installs. A local push entrypoint keeps the
cluster independent of a remote Git service while giving one ordered, tested
path with a recorded revision.

## Revisit trigger

Multiple operators needing concurrent deployments, or a real requirement for
continuous reconciliation from Git. A remote GitOps controller can then be
introduced without changing chart ownership.
