# 0021 — OpenCode read-only cluster access and on-demand emulator

**Status:** Accepted · **Recorded:** 2026-12-23

## Context

The OpenCode sandbox is useful for regular cluster log/alert review and
questions, and for Android testing, without granting write access or Secret
visibility. A separate LAN Android emulator would expose unauthenticated ADB
over the LAN and require host-side setup.

## Decision

- Give the OpenCode pod a dedicated `opencode-reader` ServiceAccount with
  `automountServiceAccountToken: false` and a projected short-lived token (the
  K3s audience `https://kubernetes.default.svc.cluster.local`). A read-only
  ConfigMap kubeconfig references `tokenFile` and the projected CA; no static
  token is stored in ConfigMap/Secret.
- Bind an explicit read-only ClusterRole (`srv0-opencode-reader`) with
  get/list/watch on selected namespaced/cluster resources (pods, pods/log,
  events, deployments/workloads, services, nodes, PVCs/PVs, ConfigMaps,
  NetworkPolicies, ingress/cert/HelmChart metadata). No Secrets, no exec/
  attach/port-forward/proxy, no writes, no wildcards. Helm release history is
  unavailable because Helm stores releases in Secrets.
- Allow the OpenCode pod narrowly to Prometheus (`kube-prometheus-stack-prometheus.base:9090`), Loki
  (`base:3100`), and Grafana (`base:3000`). Grafana access uses a dedicated
  Viewer-role service account token in `apps-privileged/opencode-grafana-token`
  (created by `scripts/opencode-grafana-token.sh`, never admin credentials).
- Run a headless Android emulator as an on-demand runc Deployment
  (`android-emulator`, default `replicas: 0`) in `apps-privileged` using a
  pinned `budtmo/docker-android` image, `EMULATOR_HEADLESS=true`,
  `EMULATOR_GPU=off` (guest software rendering; host SwiftShader segfaults in
  this container), no window, ephemeral `/dev/shm`, and a Service on port 5555.
  Expose `/dev/kvm` as new generic device resource `infra.local/kvm` with
  device-plugin `count: 1`, so only one emulator can run on srv0.
- The emulator image needs `allowPrivilegeEscalation: true` and minimal caps
  because its entrypoint runs `sudo chown /dev/kvm`; the device is already 0666
  on the host. No privileged/hostNetwork/hostPath/host devices beyond KVM.
- Let `opencode-reader` scale only the `android-emulator` Deployment via a
  namespaced Role on `deployments/scale` with `resourceNames:
  ["android-emulator"]` (`get`/`patch`/`update`). No create/edit permissions.
  The sandbox instructions require scaling up before use and back to 0 after.
- Ship an `android-emulator` lifecycle helper via the `android-emulator-script`
  ConfigMap beside the emulator template, mounted into the opencode pod on
  `PATH`; it only handles `up`/`down`/`status`, leaving test setup to project
  scripts.
- Run the opencode sandbox container with a custom 2Gi request / 16Gi memory
  limit so Flutter/Gradle/Kotlin builds fit without lowering the project's
  checked-in Gradle JVM budget.
- NetworkPolicies allow only the `opencode` pod to reach emulator TCP 5555,
  and only the opencode pod to reach the three observability endpoints. No
  LAN ADB egress is opened.
- Pre-install persistent tooling in an init container: Homebrew `kubectl` and
  `helm`; official Adoptium Temurin JDK 21; official Google Android
  command-line tools, platform-tools, current platform/build-tools under
  `$HOME/android-sdk` (licenses accepted). Flutter is not installed globally;
  projects use their bundled checkout/submodule or clone it into `$HOME`.
- Keep the `cluster-security-review` skill in the repo at
  `.agents/skills/cluster-security-review/SKILL.md` (alongside the other repo
  skills) for read-only, since-last periodic cluster
  log/Falco/Prometheus/Grafana review; it is not baked into the sandbox
  config and is discovered from an Infra checkout.
- Provide `GH_TOKEN` to `gh` and configure git's HTTPS credential helper in the
  init container (`gh auth setup-git`) so private repository clone/push works.
  The token comes from the dedicated gitignored `opencode.githubToken`; use a
  scoped token and never print it.

## Why / lesson

Making the emulator a fixed Deployment and granting only the scale subresource
keeps the agent from creating arbitrary pods, while the KVM device plugin gives
a single reusable, ephemeral device without LAN ADB exposure. The read-only
RBAC allow-list must never include Secrets, and Helm release inspection cannot
be granted without Secret access.

## Consequences

Guest emulator ADB remains unauthenticated but is cluster-only and restricted
to the opencode pod; the emulator container runs with sudo-capable setup and
KVM, which is a host virtualization capability on srv0 (new device exception).
Falco still does not observe inside Kata guests or the emulator guest.
`opencode-home-pvc` may need expansion if SDK/Gradle caches grow.

## Revisit trigger

OpenCode needs write access or a different emulator image/API level, the
emulator requires privileged mode or host networking, another workload needs
KVM, or the Grafana Viewer token flow changes.

## References

[Security AR-24](../reference/security.md#accepted-risks) ·
[Apps reference: OpenCode sandbox](../reference/apps.md#opencode-sandbox) ·
[Platform hardware](../reference/platform.md#hardware) ·
[Observability reference](../reference/observability.md) ·
[Decision 0020](0020-opencode-sandbox.md)
