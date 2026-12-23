#!/bin/bash
# DESC: Start the persistent OpenCode sandbox service.
# Runs as the pod's non-root user; only the mounted volumes survive restarts.
set -uo pipefail

log() {
    printf '[opencode-start] %s\n' "$*" >&2
}

export HOME="${HOME:-/home/codespace/persist}"
export HOMEBREW_PREFIX="${HOMEBREW_PREFIX:-/home/linuxbrew/.linuxbrew}"
export HOMEBREW_NO_ANALYTICS=1
export HOMEBREW_NO_AUTO_UPDATE=1
export ANDROID_HOME="$HOME/android-sdk"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export ANDROID_USER_HOME="$HOME/.android"
export GRADLE_USER_HOME="$HOME/.gradle"
export JAVA_HOME="$HOME/toolchains/temurin-21"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/opencode-runtime}"

uid="$(id -u)"
gid="$(id -g)"
for dir in \
    "$XDG_RUNTIME_DIR" \
    "$HOME/.config" \
    "$HOME/.config/opencode" \
    "$HOME/.local" \
    "$HOME/.local/bin" \
    "$HOME/.local/share" \
    "$HOME/.local/share/opencode" \
    "$HOME/.local/state" \
    "$HOME/workspace" \
    "$HOMEBREW_PREFIX"; do
    if ! sudo -n install -d -o "$uid" -g "$gid" -m 0755 "$dir" 2>/dev/null; then
        mkdir -p "$dir" || log "warning: could not create $dir"
    fi
done
chmod 700 "$XDG_RUNTIME_DIR"

export PATH="$JAVA_HOME/bin:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$HOMEBREW_PREFIX/bin:$HOMEBREW_PREFIX/sbin:$HOME/.local/bin:$HOME/.opencode/bin:$PATH"
OPENCODE="$HOME/.opencode/bin/opencode"
cd "$HOME/workspace" || log "warning: could not enter $HOME/workspace"

# apt doesn't consistently honor proxy environment variables; persist the
# proxy in its ephemeral rootfs config so sudo apt can use the broad proxy.
if [ -n "${HTTP_PROXY:-}" ]; then
    if ! {
        printf 'Acquire::http::Proxy "%s";\n' "$HTTP_PROXY"
        printf 'Acquire::https::Proxy "%s";\n' "${HTTPS_PROXY:-$HTTP_PROXY}"
    } | sudo -n tee /etc/apt/apt.conf.d/99-opencode-proxy >/dev/null 2>&1; then
        log "warning: failed to configure apt proxy"
    fi
fi

fetch_file() {
    local url="$1" out="$2"
    for _ in 1 2 3; do
        if curl -fsSL "$url" -o "$out"; then
            return 0
        fi
        sleep 3
    done
    return 1
}

opencode_installer="$(mktemp)"
if command -v curl >/dev/null 2>&1 && fetch_file https://opencode.ai/v2/install "$opencode_installer"; then
    if ! /bin/bash "$opencode_installer" --no-modify-path; then
        log "warning: OpenCode install/update failed; using an existing binary if present"
    fi
else
    log "warning: could not download OpenCode installer; using an existing binary if present"
fi
rm -f "$opencode_installer"

if [ -x "$OPENCODE" ]; then
    # Make the PVC-resident binary easy to invoke via kubectl exec; rootfs is ephemeral.
    if ! sudo -n ln -sf "$OPENCODE" /usr/local/bin/opencode 2>/dev/null; then
        log "warning: could not link /usr/local/bin/opencode"
    fi

    "$OPENCODE" service set hostname 0.0.0.0 >/dev/null 2>&1 || log "warning: failed to set OpenCode hostname"
    "$OPENCODE" service set port 49374 >/dev/null 2>&1 || log "warning: failed to set OpenCode port"
    if [ -n "${OPENCODE_PASSWORD:-}" ]; then
        "$OPENCODE" service set password "$OPENCODE_PASSWORD" >/dev/null 2>&1 || log "warning: failed to set OpenCode password"
    else
        log "warning: OPENCODE_PASSWORD is empty; OpenCode will use a generated password"
    fi
    for var in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy; do
        value="${!var:-}"
        if [ -n "$value" ]; then
            "$OPENCODE" service set env "$var" "$value" >/dev/null 2>&1 || log "warning: failed to persist $var in OpenCode service env"
        fi
    done

    "$OPENCODE" service start || log "warning: OpenCode service failed to start"
else
    log "error: OpenCode binary not found at $OPENCODE"
fi

# Stay PID 1 and reap orphaned background-service processes; `sleep infinity`
# would leave stopped service processes as zombies and confuse service stop/set.
if command -v python3 >/dev/null 2>&1; then
    exec python3 -c '
import os, signal, sys, time

def stop(_signum, _frame):
    sys.exit(0)

signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)
while True:
    try:
        while True:
            pid, _ = os.waitpid(-1, os.WNOHANG)
            if pid == 0:
                break
    except ChildProcessError:
        pass
    time.sleep(1)
'
else
    exec sleep infinity
fi
