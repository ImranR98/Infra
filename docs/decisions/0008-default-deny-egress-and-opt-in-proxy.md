# 0008 — Default-deny egress, ingress boundary, opt-in proxy

**Status:** Accepted · **Recorded:** 2026-12-21

## Context

Kubernetes NetworkPolicies are allowlists once a pod is selected. A simple
per-app egress matrix grows quadratically and is easy to get wrong; broad
`10.42/10.43` egress would remove containment. Some apps fetch known service
domains, while browser-like tools must fetch arbitrary user URLs.

## Decision

- `base`, `apps`, `apps-privileged`, and `platform` default-deny egress and add
  named allows. `apps`/`apps-privileged` allow DNS, same-namespace, public
  internet, apiserver, and `base/ntfy`; app-to-app access is decided by
  **destination ingress policies**. Do not restore broad pod/service CIDR egress.
- `base` allows only DNS, same-namespace, apiserver, and internet; no base→LAN
  or general base→app traffic.
- Internet egress goes direct for unlabelled apps or through explicit Squid
  listeners: strict `:3128` allowlist and broad `:3129` arbitrary-URL listener
  (telemetry blocked). In `enforce` mode, labelled pods lose direct 80/443.
- Direct exceptions are explicit and reviewed (apps ignoring proxy env, some
  root/hostNetwork services, etc.); DNS filtering is out of scope for this proxy.

## Why / lesson

Putting the app-to-app decision at the destination keeps the policy set small:
a new app is reachable only from Traefik until an ingress allow is added. The
two-tier explicit proxy covers both metadata-fetching and arbitrary-URL apps
without transparent interception, per-pod iptables, or a CNI migration.

## Consequences

Every new app needs an egress decision and usually a destination ingress policy.
The proxy only helps apps that honour proxy environment variables; exceptions
are weaker than a transparent proxy and must be documented in the app config.

## Revisit trigger

A CNI with transparent FQDN policy replaces the proxy, or the direct exception
list grows beyond what can be reviewed.

## References

[Guide: Network and egress](../guide/04-network-and-egress.md) ·
[Network reference](../reference/network.md) ·
[decision 0010](0010-d4ta-single-suite-and-proxy-modes.md)
