# 0022 — Vector for log-driven notifications

**Status:** Accepted · **Recorded:** 2026-12-23

## Context

Logtfy (the custom log-watching notification bridge) sent selected log events
to ntfy on `srv0` and `vps0`. Grafana rules were rejected for these streams
because unified alerting is stateful and grouped; it does not reliably notify
on every matching log line. Maintaining a separate custom service and image
also duplicated log parsing and notification plumbing.

## Decision

- Replace Logtfy with the open-source [Vector](https://vector.dev/) pipeline on
  both hosts.
- **srv0:** run a native Vector DaemonSet in `platform`
  (`chart/templates/base/observability/vector.yaml`). It uses the
  `kubernetes_logs` source with a metadata-only ClusterRole (`pods`,
  `namespaces`, `nodes` list/watch, no Secrets) for Authelia and Traefik pod
  logs, plus the host `journald` source for SSH logins. Matching events go
  one-per-request to the in-cluster ntfy Service through HTTP sinks with
  `batch.max_events: 1` and static `Title`/`Priority` headers.
- Consolidate self-hosted notifications on `srv0_services_notifications`
  (Vector, Grafana, Renovate, VPN, D4TA home relay) and
  `vps0_services_notifications` (Vector), and consolidate public `ntfy.sh`
  publishers (Vector preboot, OpenCanary, Uptime Kuma) on one shared topic
  variable `NTFY_SH_PUBLIC_SITE_TOPIC` (`ntfy.shPublicSiteTopic` on srv0).
  CrowdSec ban/decision notifications are disabled on both hosts. Geoblock
  notifications keep the 24-hour per-IP dedupe via Vector's `dedupe` transform.
- **vps0:** run Vector in Compose with `journald` (SSH) and `docker_logs`
  (`authelia`, `public-exposure-watch`) sources. The preboot-handshake event
  goes directly to `ntfy.sh` because it must work while srv0 is down; other
  vps0 events use the self-hosted ntfy with Vector's retry buffer.
- Do not use Grafana for these per-event streams. Grafana keeps the stateful
  metric/log alert rules; Vector owns per-event notification routing.
- Archive the Logtfy repository after replacement; its README redirects to
  Vector.

## Why / lesson

Vector covers Kubernetes, systemd journal, and Docker log sources in one
maintained upstream binary, with per-event HTTP routing, template headers, and
time-bounded dedupe. That removes the custom service/image while keeping the
same notification topics and event semantics.

## Consequences

- srv0 needs read-only hostPath mounts for container logs and the systemd
  journal, `spc_t`, and a narrow Kubernetes metadata ClusterRole; the previous
  namespaced pod-log Roles, host-journal PV/PVC, logtfy Secret, and ntfy.sh
  egress allowlist are removed.
- Vector configuration and VRL rules live in Git on both hosts; validate
  configs before deployment and test patterns against real log lines.
- vps0 preboot notifications are sent directly to `ntfy.sh`; Vector does not
  provide automatic primary-to-public failover for the other vps0 events.

## Revisit trigger

Vector cannot preserve a required event source or notification behavior, or a
different maintained log-notification service replaces it.

## References

[Guide: Observability and alerting](../guide/07-observability-and-alerting.md) ·
[Observability reference](../reference/observability.md) ·
[Vector](https://vector.dev/)
