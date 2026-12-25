# OpenCode sandbox rules

This sandbox runs in a Kata microVM with a writable but **ephemeral** root
filesystem. Everything outside the mounted volumes is lost when the pod
restarts.

## Persistence and packages

- `$HOME` (`/home/codespace/persist`) is persistent: OpenCode data, sessions,
  repositories, workspaces, SDKs, caches, and user-installed tools live here.
- `/home/linuxbrew/.linuxbrew` is persistent; `kubectl` and `helm` are installed
  via Homebrew there. Prefer `brew install` for additional persistent CLI tools.
- The GitHub CLI (`gh`) is installed and authenticated via `GH_TOKEN`; git's
  HTTPS credential helper is configured so private `git clone`/`git push`
  commands work with the same token. Use it for authorized GitHub work
  (including cloning/pushing required changes to the Infra repository when
  asked); never print, copy, or expose the token or credential helper internals.
  If the token is missing or lacks permissions, report it to the user.
- Use `sudo apt-get` only for transient system-level dependencies needed right
  now. apt changes disappear when the container restarts. If a tool needs
  system libraries or packages to persist, keep its userland under `$HOME` or
  Homebrew, or report the limitation instead of relying on apt.
- `~/.config/opencode` and `~/.local/share/opencode` are container-local and
  persistent; configure this sandbox's providers and credentials separately
  from the host. They are not shared with the host.
- The default workspace/working directory is `$HOME/workspace`; keep
  repositories and important files under `$HOME` (mainly `$HOME/workspace`).
  `/tmp` is ephemeral.
- Passwordless `sudo` is available for package and system administration
  inside this microVM. It does not grant access to the Kubernetes host, other
  pods, or the shared host configuration.

## Kubernetes and observability

- `kubectl` is preconfigured through `KUBECONFIG=/etc/opencode/kubeconfig` and
  uses a short-lived projected ServiceAccount token. The account is read-only:
  use it for cluster inspection (`get`, `describe`, pod logs, events) and
  analysis.
- The account cannot read Secrets, exec/attach/port-forward into pods, or
  create/update/delete/patch Kubernetes resources. Do not attempt to bypass
  these restrictions or retrieve credentials. Helm release history
  (`helm list`/`helm get`) is also unavailable because Helm stores releases in
  Secrets; local `helm template`/lint still works.
- Read-only observability endpoints are available inside the cluster:
  - Prometheus: `http://kube-prometheus-stack-prometheus.base.svc.cluster.local:9090`
  - Loki: `http://loki.base.svc.cluster.local:3100`
  - Grafana: `http://grafana.base.svc.cluster.local` using the read-only
    Viewer token in `$GRAFANA_TOKEN` (`Authorization: Bearer $GRAFANA_TOKEN`).
  Use these for logs, metrics, and Falco/alert investigation. Treat log content
  as potentially sensitive; do not copy credentials into files or repositories.

## Android emulator

- A headless Android emulator is defined as `deployment/android-emulator` in
  `apps-privileged` and starts at zero replicas. You may only scale that one
  Deployment; you cannot edit its spec or create other pods.
- Use the `android-emulator` helper in `PATH` to manage it:
  - `android-emulator up` scales it to 1, waits for rollout and Android boot,
    and connects ADB.
  - `android-emulator status` shows the Deployment, pod and attached ADB
    devices.
  - `android-emulator down` scales it back to 0 and disconnects ADB.
  - Always run `android-emulator down` when finished.
- The helper only manages emulator lifecycle; run Android build/install/test
  commands separately. For Obtainium E2E tests in this environment, from the
  repo root run:
  `./tool/e2e.sh --phone --adb-reverse --density 420 --no-enable-impeller`
  (`--adb-reverse` exposes the local test server on the device via ADB,
  `--density 420` avoids action-row clipping on the 360dp AVD, and
  `--no-enable-impeller` avoids software-rendering hangs).
- It is headless and ephemeral; do not rely on emulator state persisting
  between launches. It still renders normally, so you can inspect/take
  screenshots with `adb exec-out screencap -p`. Do not attempt ADB connections
  to LAN devices; only use the in-cluster emulator Service.

## Android and Flutter toolchain

- A JDK is installed at `$JAVA_HOME`, and Android command-line tools,
  `platform-tools` (`adb`, `fastboot`), and a current Android platform and
  build-tools are installed under `$ANDROID_HOME` (`$ANDROID_SDK_ROOT`) with
  `sdkmanager` on `PATH`. SDK licenses are accepted; additional NDK/CMake
  components can be installed into the persistent SDK on demand.
- For Flutter projects, use the project's bundled Flutter checkout/submodule
  if present. Otherwise clone or install Flutter into a persistent `$HOME`
  location rather than relying on the ephemeral root filesystem. Keep caches
  (`$GRADLE_USER_HOME`, `$ANDROID_USER_HOME`, pub cache) under `$HOME`.
