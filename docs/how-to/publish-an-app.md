# Publish an app or route

`srv0` hostnames live only in the `edge.routes` map in
`targets/srv0/chart/values.yaml`. The chart generates the `edge-tls` certificate
SANs, `IngressRoute`s, and `ExternalName` aliases from that map. Requires an
existing workload Service in `apps`, `base`, `platform`, or `apps-privileged`.

## Add or change an srv0 route

Add one entry:

```yaml
edge:
  routes:
    myapp:
      exposure: public
      service: {name: myapp, namespace: apps, port: 8080}
      middlewares: [crowdsec-bouncer, geoblock, forwardauth-authelia]
```

- `exposure: public` attaches the route to both `websecure` (LAN/VPN) and
  `websecure-proxy` (public tunnel).
- `exposure: private` attaches it only to `websecure` and prepends
  `private-access` (LAN + VPN ranges).
- To gate only one path on a public host, add a rule with `private: true`.
- Use `middlewares: []` only when you intentionally want no filters (for
  example an app that authenticates itself or an internal callback). Choose
  auth deliberately: Authelia forward-auth for admin UIs, app-native/OIDC for
  apps that support it, or private-only where appropriate.
- `service.name`/`namespace`/`port` must match the workload Service. API
  routes use `internal: api@internal`. For path-specific upstream overrides,
  add `rules` with `path`, optional `pathType`, `service`, and
  `middlewares`.
- Middleware order is the order in `middlewares` and is authoritative here;
  available middlewares are defined in `templates/edge/edge-middlewares.yaml`,
  `rate-limits.yaml`, and `values.yaml`. Do not copy a route list elsewhere.

## Publish a vps0 app

Apps running on `vps0` are routed by Traefik Docker labels in the Compose file
under the vps0 domains. Follow the existing service's label pattern; choose the
same auth/security middleware stack as comparable public apps. Private srv0
hosts are never added to vps0.

## Validate and deploy

```bash
bash scripts/validate.sh srv0
# also validate vps0 if its Compose changed
bash scripts/validate.sh vps0
```

Deploy with [Deploy and verify](deploy.md). On the next `srv0` deploy,
`edge-tls` reissues with the new SAN if needed. Verify:

```bash
kubectl -n edge get certificate edge-tls
kubectl -n edge get ingressroute,middleware
```

Then test from the correct side: public hostname via the internet path, private
route from LAN/VPN, and check the app's logs/auth response. If something fails,
see [Inspect and troubleshoot](inspect-and-troubleshoot.md).
