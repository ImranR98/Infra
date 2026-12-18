# 0006 — Traefik IngressRoutes and in-cluster NFS

## Decision

`srv0-edge` keeps Traefik `IngressRoute`/`Middleware` CRDs generated from the
single `EDGE_ROUTES` map. The cluster keeps the in-cluster NFS server for RWX
app data, with `local-apps` for SQLite/POSIX workloads. No Gateway API or
storage-class migration is planned.

## Why

The existing edge stack depends on Traefik-specific middleware/plugin behavior
(Authelia forward-auth, CrowdSec, geoblock, rate limits) that does not map
one-to-one to Gateway API filters. NFS is local to the single node and already
handles the RWX requirements; `local-apps` covers locking-sensitive stores.
Both choices are stable and well documented.

## Revisit trigger

Gateway API support covers the required middleware chain or multiple teams
need standard HTTPRoute ownership; storage needs change with multi-node RWX,
performance or separate NAS hardware.
