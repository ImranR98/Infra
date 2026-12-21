# 0001 — System shape: K3s on srv0, Compose elsewhere

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

The homelab has one always-on server (`srv0`) running many long-lived apps and
shared services, a public VPS (`vps0`), and several small machines used for
local inference or camera streaming. Most apps need Kubernetes features
(Deployments, Services, IngressRoutes, cert-manager, PVCs, NetworkPolicies), but
the satellites are simple single-purpose stacks.

## Decision

- `srv0` runs K3s with embedded etcd, `wireguard-native` flannel, the join
  script, and the descheduler, remaining multi-node-capable even with one node.
- `vps0`, `bigpc`, `pc`, and `rpi` use Docker Compose.
- The public-exposure WireGuard client on `srv0` stays a Compose sidecar outside
  K3s so remote access survives a K3s outage.
- The Main-data owner is a singleton node label (`infra.local/hostpath-main`).

## Why / lesson

Kubernetes pays for itself on `srv0` because the app set uses its routing,
storage, and policy primitives. Running Kubernetes on every small machine would
add maintenance without adding capability. Keeping the tunnel outside the
cluster avoids making the only remote path depend on the cluster being healthy.

## Consequences

The repo has two deployment models (Helm chart for K3s, `infra-compose.service`
for Compose targets) and therefore two documented deploy paths. Multi-node
support is intentionally kept rather than assumed unnecessary.

## Revisit trigger

A satellite needs Kubernetes-only features, or the cluster moves to multiple
nodes with a different storage/topology model.

## References

[Guide: Start here](../guide/00-start-here.md) ·
[Platform reference](../reference/platform.md#k3s-on-srv0)
