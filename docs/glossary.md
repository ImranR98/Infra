# Glossary

Plain-English definitions for terms used throughout these docs. Terms are
grouped by topic; follow the linked chapters for how they fit together.

## Machines and deployments

- **Target** — one managed machine or checkout under `targets/` (`srv0`, `vps0`, `bigpc`, `pc`, `rpi`).
- **srv0** — the main server. Runs the K3s cluster, shared storage, observability, and most apps.
- **vps0** — the public VPS. Runs the public edge and public apps that terminate there.
- **Satellites** (`bigpc`, `pc`, `rpi`) — small Docker Compose machines for local inference, camera streams, and similar jobs.
- **Orchestrator** — the tool that runs and restarts containers: K3s on `srv0`, Docker Compose elsewhere.
- **Docker Compose** — runs a group of containers from one YAML file.
- **K3s** — a lightweight Kubernetes distribution.
- **Kubernetes (K8s)** — a container orchestrator that schedules pods, services, and storage.
- **Namespace** — a named section of a Kubernetes cluster used to group and isolate resources.
- **Helm** — the package manager for Kubernetes; a chart is a template bundle.
- **HelmChart CR** — a K3s custom resource that tells K3s to install an upstream Helm chart asynchronously.
- **No-build model** — this repo has no compile step; committed manifests/templates plus gitignored config are deployed directly.
- **Render** — expand Helm templates into Kubernetes YAML without applying it.
- **CI** — continuous integration, meaning the automated checks that run on pushes and pull requests.

## Configuration and secrets

- **`config/`** — gitignored machine-specific values and secrets.
- **`config_template/`** — committed templates copied into `config/` and filled with real values.
- **Machine facts** — generated values such as UID, Docker group ID, and state paths written by `scripts/prereqs.sh` into a target's `compose/.env`.
- **Secret** — sensitive data such as passwords or tokens. In Kubernetes, a Secret object stores and mounts/injects it.
- **ConfigMap** — non-secret configuration data for pods.
- **External Secret / encrypted secrets** — not used here; real values stay outside Git.
- **Placeholder** — an angle-bracket token like `<SERVICES_DOMAIN>` replaced by machine-specific values at runtime.

## Kubernetes building blocks

- **Pod** — the smallest schedulable unit in Kubernetes, usually one app container plus optional sidecars.
- **Deployment** — manages replicated stateless pods.
- **StatefulSet** — manages pods that need stable identity or ordered start/stop.
- **DaemonSet** — runs one pod on every selected node.
- **Job / CronJob** — runs a task once or on a schedule.
- **Service** — a stable virtual address that load-balances to pods.
- **IngressRoute** — Traefik's custom route resource, used instead of Kubernetes Gateway/HTTPRoute here.
- **Middleware** — a Traefik component that transforms or gates requests (auth, rate limits, headers, plugins).
- **ExternalName Service** — a DNS alias in one namespace that points to a Service in another namespace.
- **CRD / CR** — Custom Resource Definition (a new Kubernetes API type) and a custom resource (an instance of it).
- **ServiceAccount (SA)** — an identity Kubernetes assigns to a pod for API access.
- **RBAC** — role-based access control: who may do what in Kubernetes.
- **Role / RoleBinding** — namespace-scoped permissions and their assignment.
- **ClusterRole / ClusterRoleBinding** — cluster-wide permissions and their assignment.
- **Kubeconfig** — the client configuration that lets `kubectl` talk to a cluster.
- **PSA (Pod Security Admission)** — Kubernetes enforcement of pod security profiles (`baseline`, `restricted`, `privileged`).
- **CRI** — Container Runtime Interface, how Kubernetes talks to the container runtime.
- **CNI** — Container Network Interface, the plugin model that connects pods and enforces NetworkPolicies.
- **NetworkPolicy** — Kubernetes allowlist controlling pod ingress and egress.
- **Ingress / Egress** — traffic entering a pod/namespace and traffic leaving it.
- **hostPort / hostNetwork** — exposing a pod port on the node, or sharing the node's network namespace; hostNetwork bypasses CNI policies.
- **Pod CIDR / Service CIDR** — IP ranges assigned to pods and Services (`10.42.0.0/16` and `10.43.0.0/16` here).
- **Kubelet** — the node agent that starts pods and reports node/pod metrics.

## Storage and backups

- **PV (PersistentVolume)** — cluster storage resource.
- **PVC (PersistentVolumeClaim)** — a pod's namespaced request for storage.
- **StorageClass** — template that dynamically provisions PVs.
- **RWX / RWO** — storage access modes: read-write-many (multiple nodes) and read-write-once (one node).
- **NFS** — network filesystem used for shared app data.
- **`nfs-apps`** — default RWX StorageClass backed by the in-cluster NFS server.
- **`local-apps`** — RWO local-path storage for SQLite and POSIX-sensitive workloads.
- **`hostpath`** — static PV/PVC pairs pinning host directories (such as the Main tree) to one node.
- **`root_squash`** — NFS setting that maps root on the client to `nobody` on the server.
- **`no_root_squash`** — disables that mapping; used only for reviewed per-app exports.
- **virtiofsd** — Kata's shared-filesystem daemon; it opens shared paths as host root.
- **Snapshot** — a point-in-time copy written under `state_backups/`.
- **Syncthing** — file replication used to copy `state_backups/` to trusted devices.
- **`auto-backup: "true"`** — PVC label that opts persistent app state into the backup task.
- **`backup.infra/exclude`** — annotation listing rebuildable paths to skip during backup.
- **`state_backups/`** — snapshot tree (`snapshots/`, `latest`).

## Runtime and isolation

- **Container** — isolated process with its own filesystem and namespaces.
- **runc** — the standard container runtime.
- **Kata Containers / microVM** — a lightweight virtual machine used to isolate selected workloads.
- **RuntimeClass** — Kubernetes setting selecting the runtime (`kata-qemu-runtime-rs` here).
- **SELinux** — host mandatory access control; `spc_t` is a privileged container domain, `container_kvm_t` confines the VMM.
- **seccomp** — syscall filtering; `RuntimeDefault` uses the runtime's default profile.
- **`allowPrivilegeEscalation: false`** — prevents a process from gaining more privileges.
- **Capabilities drop `ALL`** — removes Linux capabilities unless explicitly added back.
- **Falco** — syscall/security event detector; modern eBPF mode observes host and runc pods, not guest syscalls inside microVMs.
- **eBPF** — in-kernel programmable probes used by Falco.

## Networking, edge, and access

- **TLS termination** — decrypting HTTPS at a proxy; **TLS passthrough** forwards encrypted bytes without decrypting.
- **Certificate / SAN** — proof of identity for a hostname; Subject Alternative Names are the exact hostnames it covers.
- **ACME / HTTP-01** — automated certificate issuance using an HTTP challenge.
- **Traefik** — the reverse proxy and router used on `vps0` and `srv0`.
- **Edge** — the front door that terminates TLS and applies routing/security controls.
- **`edge.routes`** — the single srv0 hostname map that generates routes, aliases, and the certificate SANs.
- **`private-access`** — middleware allowing only LAN and VPN source ranges.
- **PROXY protocol** — carries the original client IP through a TCP passthrough proxy.
- **NAT** — rewriting packet addresses/ports; **DNAT** forwards inbound ports, **SNAT** rewrites source, **MASQUERADE** is a form of SNAT.
- **MTU / MSS clamping** — maximum packet/segment size controls that prevent fragmentation on encapsulated links.
- **WireGuard** — encrypted point-to-point tunnel protocol.
- **AmneziaWG** — a WireGuard-compatible VPN with obfuscation options; used for the user VPN.
- **`public-exposure` tunnel** — WireGuard link from `vps0` to `srv0` carrying public `home.*` TLS and peer traffic.
- **Remote-access VPN** — AmneziaWG server on `srv0` giving clients a `10.100.0.0/24` address.
- **Split-horizon DNS** — VPN DNS answers homelab names with the VPN address while forwarding other names upstream.
- **initramfs / LUKS / preboot** — early-boot environment used to unlock the encrypted disk before the OS starts.
- **CrowdSec** — intrusion prevention system; **LAPI** is its local API, **AppSec** its web application firewall, and a **bouncer** enforces decisions in Traefik.
- **Authelia** — SSO and forward-auth/identity provider.
- **Forward-auth** — a proxy subrequest to an auth service before forwarding to the app.
- **OIDC** — OpenID Connect, an identity protocol used by apps that support native login with Authelia.
- **Geoblock** — Traefik plugin restricting allowed countries/regions.
- **Rate limit** — per-client request limit used as defense in depth.
- **WAF** — web application firewall.
- **Squid / egress proxy** — explicit HTTP(S) forward proxy controlling outbound app traffic.
- **Strict / broad / direct proxy mode** — allowlisted proxy (`:3128`), arbitrary-destination proxy (`:3129`), or no proxy (`direct`).
- **`NO_PROXY`** — comma-separated hosts/CIDRs that bypass an HTTP proxy.
- **CoreDNS** — Kubernetes DNS server; the VPN DNS pod also uses CoreDNS.

## Observability and operations

- **Alloy** — Grafana observability collector; here the official `alloy` chart runs logs-only Alloy to ship pod logs into Loki.
- **Prometheus** — metrics time-series database and native scraper, deployed by kube-prometheus-stack.
- **Loki** — log aggregation store.
- **Grafana** — dashboards and unified alerting.
- **Alertmanager** — Prometheus/Alertmanager alert router used for alert notifications.
- **ntfy** — self-hosted notification service, with public `ntfy.sh` fallback topics.
- **Vector** — open-source observability pipeline used only for per-event log→ntfy notifications on `srv0`/`vps0`.
- **OpenCanary** — honeypot service that alerts on probes.
- **Uptime Kuma** — external watchdog on `vps0`.
- **Renovate** — automated dependency/update PR bot.
- **Digest** — content-addressed image identifier (`sha256:...`).
- **OCI** — distribution format for container images and Helm charts.
- **Image pin** — immutable reference (tag+digest or tag-only exception) used for reproducible deploys.
- **SUC (system-upgrade-controller)** — runs K3s upgrade Plans.
- **D4TA** — the multi-module personal-data suite; **FL0W** is its task/backup module, **TAG5** its web-push module.
