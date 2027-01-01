# Deploy and verify

## Prerequisites

Complete [First boot](first-boot.md) first (`prereqs.sh`, config, validation).
On `srv0`, run the kubeconfig unlock in its own terminal and **leave it open**:

```bash
bash scripts/kubeconfig-unlock.sh
```

It grants your user a temporary ACL on the root-only kubeconfig, points
`~/.kube/config` at it, and removes the ACL/symlink on Ctrl-C or `--lock`. Do
not run it on a machine with an important personal `~/.kube/config`; it
replaces that path with a symlink while active.

## srv0 — install prereqs and deploy

In a second terminal:

```bash
# Official SUC controller: install once, re-run when the pinned release changes.
# The srv0 chart owns the K3s upgrade Plans.
SUC_VERSION=v0.21.1
kubectl apply --server-side --force-conflicts -f \
  "https://github.com/rancher/system-upgrade-controller/releases/download/${SUC_VERSION}/crd.yaml"
kubectl apply --server-side --force-conflicts -f \
  "https://github.com/rancher/system-upgrade-controller/releases/download/${SUC_VERSION}/system-upgrade-controller.yaml"
kubectl label namespace system-upgrade \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite
kubectl -n system-upgrade rollout status deployment/system-upgrade-controller --timeout=180s

# On first install and before any Traefik chart bump:
bash scripts/apply-traefik-crds.sh

# Deploy the single srv0 release. The host timezone is passed to the chart.
tz="$(timedatectl show -p Timezone --value)"
helm upgrade --install srv0 targets/srv0/chart -n base --create-namespace \
  -f targets/srv0/chart/values.yaml -f config/srv0/values.yaml \
  --set-string platform.timezone="$tz" --set-string d4ta.timezone="$tz" \
  --dependency-update --timeout 15m
```

Set the srv0 host timezone (`sudo timedatectl set-timezone <IANA-ZONE>`) to
the zone you want containers to use; the chart receives it at deploy time.

The first `helm upgrade --install srv0` after a kubectl-applied state may need
`--take-ownership`; normal upgrades do not. The chart builds its
D4TA dependency into gitignored `targets/srv0/chart/charts/`;
`validate.sh` does this, and `--dependency-update` covers direct runs.

**`helm upgrade` success is not rollout success.** Upstream charts are
installed asynchronously through `helm.cattle.io/HelmChart` CRs. Verify:

```bash
kubectl get helmcharts -A
for ns in base apps platform apps-privileged edge; do
  kubectl -n "$ns" get deploy,statefulset,daemonset -o name |
    while read -r r; do
      kubectl -n "$ns" rollout status "$r" --timeout=120s || echo "FAILED: $ns/$r"
    done
done
kubectl get pods -A --no-headers | grep -vE 'Running|Completed' || echo "pods OK"
kubectl get --raw /readyz
kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | tail -20

# This binding must stay yes; a past release uninstall deleted it and froze metrics.
kubectl auth can-i --as=system:serviceaccount:platform:kube-state-metrics \
  list pods --all-namespaces
```

After a HelmChart upgrade, completed `helm-install-*` Jobs stay; deleting one
makes K3s recreate the Job/ServiceAccount/ClusterRoleBinding. If you need to
clean up installer identity, delete only the completed helm-controller-created
ServiceAccount/ClusterRoleBinding, not the Job:

```bash
kubectl get helmcharts.helm.cattle.io -A -o json |
  jq -r '.items[] | [.metadata.namespace,.metadata.name] | @tsv' |
  while IFS=$'\t' read -r ns chart; do
    kubectl -n "$ns" get job "helm-install-$chart" \
      -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' |
      grep -qx True || continue
    kubectl -n "$ns" delete sa "helm-$chart" --ignore-not-found
    kubectl delete clusterrolebinding "helm-$ns-$chart" --ignore-not-found
  done
```

Do not uninstall/reinstall the release to fix async state. Traefik is
self-managed by the `srv0` chart; run `scripts/apply-traefik-crds.sh` before a
Traefik bump. See [Edge reference](../reference/edge.md).

## Compose targets

`scripts/prereqs.sh` installs and enables a per-host `infra-compose.service`
containing the target's Compose file, config env (`vps0`/`bigpc`), machine-fact
`.env`, and `vps0` private overlay. Re-run `scripts/prereqs.sh` if Compose files,
overlay paths, or the host timezone changed; it records the host timezone as
`HOST_TIMEZONE` in the machine-fact `.env`. Then:

```bash
sudo systemctl restart infra-compose.service
sudo systemctl status --no-pager infra-compose.service
sudo journalctl -u infra-compose.service --no-pager -n 50
```

On `vps0`, run `bash targets/vps0/authelia/render.sh` before restarting when
Authelia config changes. Use `sudo docker compose ... ps/logs` with the flags
embedded in the unit for container-level inspection.

`srv0`'s public-exposure sidecar is managed directly:

```bash
sudo docker compose \
  --env-file config/srv0/compose.env \
  -f targets/srv0/compose/compose.yaml \
  --env-file targets/srv0/compose/.env \
  up -d
```

## Post-deploy checks

- Check the relevant app/route from outside and from LAN/VPN.
- For `edge.routes` changes, wait for `edge-tls` `Ready` and check the SANs:
  `kubectl -n edge get certificate edge-tls`.
- For alerting changes, check Grafana provisioning logs and rule health; see
  [Inspect and troubleshoot](inspect-and-troubleshoot.md).
