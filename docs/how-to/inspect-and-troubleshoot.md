# Inspect and troubleshoot

Read-only checks first. On a host that needs `kubectl`, unlock kubeconfig in a
separate terminal and keep it open (`bash scripts/kubeconfig-unlock.sh`; Ctrl-C
or `--lock` cleans up). Never print Secret bodies or rendered real config
(`kubectl get secret -o yaml`, `helm get values`/`manifest`).

## Cluster and rollout health

```bash
kubectl get nodes -o wide
kubectl get helmcharts -A
kubectl get pods -A -o wide
kubectl get networkpolicy -A
kubectl -n edge get certificate,ingressroute,middleware
kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | tail -30
kubectl get --raw /readyz
```

For a release check, use the rollout loop in [Deploy and verify](deploy.md):
it covers `base`, `apps`, `platform`, `apps-privileged`, and `edge`.

## Logs and storage

```bash
kubectl -n base logs deploy/grafana --since=5m
kubectl -n base logs deploy/prometheus -c prometheus-server --tail=100
kubectl -n platform logs ds/alloy --since=5m
kubectl -n platform logs deploy/nfs-server --tail=100
bash scripts/egress-report.sh 24h
```

PVC/PV and snapshot checks:

```bash
kubectl get pvc,pv -A
kubectl -n platform get pods -l app.kubernetes.io/name=csi-driver-nfs
bash scripts/state-restore.sh list
```

Host-side NFS and disk checks (on `srv0`):

```bash
df -h / /var/lib/rancher
sudo exportfs -v
sudo systemctl status k3s
```

## Edge, tunnel, and VPN

```bash
kubectl -n edge get certificate,ingressroute,middleware
kubectl -n edge describe certificate edge-tls
```

On `vps0`, inspect the hub and NAT rules (read-only):

```bash
sudo docker logs public-exposure-server-wg --tail=100
sudo iptables -S INPUT
sudo iptables -S FORWARD
sudo iptables -t nat -S
sudo iptables -t mangle -S FORWARD
wg show pubexp-server0
```

On `srv0`:

```bash
sudo docker logs public-exposure-client-wg --tail=100
sudo iptables -S INPUT
sudo iptables -S FORWARD
sudo iptables -t mangle -S FORWARD
sudo iptables -t mangle -S OUTPUT
wg show pubexp-client0
```

VPN peers via the shared UAPI socket; list files without printing config/keys:

```bash
kubectl -n platform get pods -l app=remote-access-amneziawg -o wide
sudo iptables -t nat -S POSTROUTING | grep 10.100.0.0/24
sudo iptables -S FORWARD | grep 10.100.0.0/24
```

## Prometheus, Grafana, and Alloy

Open separate terminals for the port-forwards; each blocks until Ctrl-C:

```bash
kubectl -n base port-forward svc/prometheus 9090:9090
kubectl -n base port-forward svc/grafana 13080:80
```

In another terminal:

```bash
curl -s http://localhost:9090/api/v1/targets | jq '.data.activeTargets[] | {job: .labels.job, health: .health, error: .lastError}'
curl -s http://localhost:9090/api/v1/rules | jq .   # empty by design
```

Check Alloy, Prometheus and Grafana logs:

```bash
kubectl -n platform logs ds/alloy --since=5m | grep -iE 'error|warn'
kubectl -n base logs deploy/grafana -c grafana --since=5m | grep -iE 'provisioning|alert|error'
kubectl -n base logs deploy/prometheus -c prometheus-server --since=5m | grep -iE 'error|reload'
# Grafana alert state and contact point are in Grafana Alerting; the admin
# password lives in the grafana-admin-secret, never print it.
```

Test Grafana alert delivery from Alerting → Contact points (Test) or UI rule
preview, then check `kubectl -n base logs deploy/ntfy`. Per-event Authelia/SSH
and geoblock delivery is still Vector; check
`kubectl -n platform logs -l app.kubernetes.io/name=vector --tail=100`.

## Compose targets

Use the flags embedded in `infra-compose.service` with `sudo docker compose` to
run `ps`, `logs --tail=100 <service>`, or `config --format yaml` (avoid raw
config output if it contains secrets). Host-level checks:

```bash
sudo systemctl status --no-pager infra-compose.service
sudo journalctl -u infra-compose.service --no-pager -n 100
sudo docker ps
sudo docker image ls
```

## Common symptoms

| Symptom | Check first |
|---|---|
| Public `home.*` fails | Tunnel + hub NAT, srv0 `websecure-proxy`/PROXY trust, edge/app NetworkPolicies |
| Private route 403 | `private-access` LAN/VPN ranges and websecure-only placement |
| VPN connects but names fail | Client DNS `10.100.0.1`, remote-access DNS pod, CoreDNS bind/zone |
| Portal/route 404 or 502 | `edge.routes` entry, generated IngressRoute/ExternalName, Service readiness, error logs |
| TLS not ready | `edge-tls` status, solver Ingress/policy, vps0 HTTP passthrough |
| App can't reach internet | Egress mode/proxy env, `NO_PROXY`, matching Squid ACL, `egress-report.sh` |
| Alert not delivered | Source emitted → collector → rule health → ntfy contact point/token |
| PVC Pending | StorageClass/PV binding, NFS server/client health, access mode |
| Backup missing | PVC label, exclude paths, State Backups logs, snapshot manifest |

Contract details and exact tables are in the reference pages linked from the
[documentation index](../README.md).
