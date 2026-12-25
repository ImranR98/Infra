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
kubectl -n base logs sts/prometheus-kube-prometheus-stack-prometheus -c prometheus --tail=100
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

## Prometheus, Alertmanager, and Grafana

Open separate terminals for the port-forwards; each blocks until Ctrl-C:

```bash
kubectl -n base port-forward svc/kube-prometheus-stack-prometheus 9090:9090
kubectl -n base port-forward svc/kube-prometheus-stack-alertmanager 9093:9093
kubectl -n base port-forward svc/grafana 13080:80
```

In another terminal:

```bash
curl -s http://localhost:9090/api/v1/rules | jq .
curl -s http://localhost:9090/api/v1/alerts | jq .
curl -s http://localhost:9093/api/v2/alerts | jq .
curl -s http://localhost:9093/metrics | grep alertmanager_notifications_
```

Check logs and rendered Prometheus config via the operator:

```bash
kubectl -n base logs deploy/grafana -c grafana --since=5m | grep -iE 'provisioning|error'
kubectl -n base logs sts/prometheus-kube-prometheus-stack-prometheus -c prometheus --since=5m | grep -iE 'error|reload'
kubectl -n base port-forward svc/grafana 13080:80
# Grafana admin API uses the grafana-admin-secret; avoid printing credentials.
```

Test Alertmanager delivery by posting a synthetic alert to
`http://localhost:9093/api/v2/alerts` and checking ntfy publication counts in
`kubectl -n base logs deploy/ntfy`.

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
