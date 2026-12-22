# 0019 — Open WebUI runs on bigpc beside llama.cpp

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

Open WebUI ran as a Kata microVM on srv0 with Pipelines and Redis, consuming
~1.2 GiB of live memory while its llama.cpp backend runs on bigpc. When bigpc
is down the srv0 UI is unusable, and running it separately split the model/UI
lifecycle across hosts.

## Decision

- Run Open WebUI, Pipelines, and Redis in Compose on bigpc (port 8081, state
  under `${COMPOSE_STATE_DIR}/open-webui/`, OIDC via Authelia with the existing
  `open-webui` client). No existing srv0 Open WebUI data is migrated.
- Expose it to srv0 Traefik through a selectorless `open-webui` Service +
  EndpointSlice pointing at `platform.hosts.bigpc:8081`; keep the existing
  `gpt.<SERVICES_DOMAIN>` edge route, TLS SAN, and OIDC callback unchanged.
- Remove the srv0 open-webui Deployment, Secret, PVCs, NFS export/PV/PVC, and
  the `open-webui-pipelines` `no_root_squash` exception.
- Leave other microVM memory ceilings unchanged; Linkwarden's 16 GiB ceiling
  remains for scrape spikes and is documented in its template.

## Why / lesson

Co-locating UI and model removes a cross-host runtime dependency and frees the
second-largest Kata VM on srv0. The selectorless-Service/EndpointSlice pattern
keeps the Traefik route and DNS contract stable while the workload moves to the
Compose host, matching the existing llama.cpp `models` route pattern.

## Consequences

- `gpt.<SERVICES_DOMAIN>` depends on bigpc being up; a bigpc outage is visible
  as a gateway error on that hostname.
- The Open WebUI OIDC client registration stays in srv0's Authelia config; the
  client secret must be supplied to bigpc's gitignored config.
- Removing one export leaves five `no_root_squash` exceptions; the NFS
  ownership decision and storage reference are updated accordingly.

## Revisit trigger

llama.cpp moves back to srv0, Open WebUI needs host-specific hardware/GPU
access, or a second user-facing UI requires a shared model gateway design.

## References

[Apps reference](../reference/apps.md#open-webui-contract) ·
[Storage decision 0011](0011-storage-ownership-and-nfs-exceptions.md) ·
[Storage reference](../reference/storage.md)
