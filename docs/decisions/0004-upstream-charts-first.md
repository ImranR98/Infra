# 0004 — Upstream charts first, with named exceptions

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

Hand-written Kubernetes manifests for every app recreate upstream maintenance,
while some upstream charts are unmaintained or grant more privilege than this
homelab accepts. The repo previously used a generic `app-template` pattern.

## Decision

- Prefer official upstream project charts; reject unmaintained/abandoned charts.
- Do not reintroduce the removed `app-template` pattern.
- Use native Deployments/StatefulSets where a chart cannot express the workload;
  pin app-version-sensitive chart images so Renovate tracks the app.
- Named exceptions stay custom where the upstream alternative is worse:
  the system-upgrade controller is installed from official release manifests
  rather than a chart that grants `cluster-admin`, and the NFS server keeps its
  tiny maintained image.
- Validation enforces the chart allowlist and image policy.

## Why / lesson

Upstream charts move maintenance to the project, but convenience must not widen
privilege or resurrect an unmaintained dependency. The exception list is kept
explicit so a later reader knows why not everything uses a chart.

## Revisit trigger

An exception's upstream catches up on least privilege/maintenance, or a new
upstream chart becomes unmaintained.

## References

[Platform reference: Helm](../reference/platform.md#helm) ·
[Apps reference](../reference/apps.md)
