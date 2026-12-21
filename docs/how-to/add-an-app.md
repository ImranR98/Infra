# Add an app

Use this when adding a new workload to `srv0`. For a Compose target, add a
service to its `compose.yaml`/include instead.

1. **Choose the packaging.** Prefer an official upstream chart. Use a native
   Deployment/StatefulSet only when the chart cannot express the workload or a
   documented exception applies. Never reintroduce the removed `app-template`
   pattern.
2. **Put the template in the chart.** Add `targets/srv0/chart/templates/apps/<app>.yaml`
   (or an `<app>/` folder for a multi-component app). Keep the standard resource
   order inside the file: ConfigMap/Secret → PV/PVC → workload/HelmChart →
   Service/EndpointSlice → NetworkPolicy → hook Job.
3. **Split values correctly.** Deployment-configurable keys go only in
   `targets/srv0/config_template/values.yaml` (and its filled copy
   `config/srv0/values.yaml`). Committed chart structure stays in
   `targets/srv0/chart/values.yaml`. Never put secret values in HelmChart
   `valuesContent`; create a Secret in the outer chart and use
   `valueFrom.secretKeyRef` or a Secret volume. (One existing exception is
   documented in `AGENTS.md`/decision 0003.)
4. **Size and secure it.** Pick an `infra.resources` tier (raw `memory:`/`cpu:`
   keys fail validation). Request hardware only via `infra.local/amd-igpu`,
   `infra.local/vaapi`, or `infra.local/conbee`. Keep native pod fields:
   `automountServiceAccountToken: false` unless the app calls the API,
   `allowPrivilegeEscalation: false`, drop `ALL` capabilities with explicit
   adds, and `RuntimeDefault` seccomp. Privileged/hostPath/hostNetwork/hostPort
   workloads belong in an exception namespace (`platform` or
   `apps-privileged`), not `base`/`apps`.
5. **Expose it.** Add the Service and an entry in `edge.routes` in
   `targets/srv0/chart/values.yaml` (public or private, middlewares, optional
   path rules). Do not create per-app route files or add hostnames elsewhere.
   See [Publish an app or route](publish-an-app.md).
6. **Add NetworkPolicies.** Baseline ingress/egress policies live in
   `chart/templates/base/network/` (the shared app egress baseline is in
   `egress-apps-baseline.yaml`); app-specific destination ingress policies
   stay with the app template. Decide egress: start direct if unsure, then use
   `bash scripts/egress-report.sh 24h` and move it to strict/broad proxy when
   ready. Label the pod `egress-proxy: "true"` only when it is ready to lose
   direct egress. Add strict-app domains to the matching ACL in
   `chart/templates/base/network/egress-proxy.yaml`.
7. **Back up persistent state.** Write ordinary PVCs inline; use
   `infra.staticNfsPvPvc` (`_storage.tpl`) for static NFS PV/PVC pairs. Label
   PVCs that hold app state `auto-backup: "true"`; exclude rebuildable caches
   with `backup.infra/exclude`. Leave replaceable bulk data unlabelled. See
   [Storage reference](../reference/storage.md) and
   [decision 0013](../decisions/0013-d4ta-state-backups.md).
8. **Pin images and let Renovate update them.** Use immutable tags/digests
   according to `scripts/check-images.sh`; do not hand-pin an app digest.
9. **Validate and deploy.** Run `bash scripts/validate.sh srv0`, deploy with
   [Deploy and verify](deploy.md), then verify the rollout, route, auth,
   network policy, backup labels, and logs.

App-specific contracts that reach into the platform (Nextcloud OIDC, D4TA,
Frigate model/cameras, Immich and Open WebUI OIDC/role mapping) are described
in the [Apps reference](../reference/apps.md).
