#!/bin/bash
# DESC: Install persistent OpenCode sandbox tools into the home/Homebrew PVCs.
# Runs in the init container as the pod's non-root user; only volumes persist.
set -uo pipefail

log() {
    printf '[opencode-tools-init] %s\n' "$*" >&2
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

uid="$(id -u)"
gid="$(id -g)"
for dir in \
    "$HOME/.android" \
    "$HOME/.config" \
    "$HOME/.config/opencode" \
    "$HOME/.gradle" \
    "$HOME/.local" \
    "$HOME/.local/bin" \
    "$HOME/.local/share" \
    "$HOME/.local/share/opencode" \
    "$HOME/.local/state" \
    "$HOME/.pub-cache" \
    "$HOME/.kube" \
    "$HOME/android-sdk" \
    "$HOME/toolchains" \
    "$HOME/workspace" \
    "$HOMEBREW_PREFIX"; do
    if ! sudo -n install -d -o "$uid" -g "$gid" -m 0755 "$dir" 2>/dev/null; then
        mkdir -p "$dir" || log "warning: could not create $dir"
    fi
done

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

if [ ! -x "$HOMEBREW_PREFIX/bin/brew" ] && command -v curl >/dev/null 2>&1; then
    log "installing Homebrew into $HOMEBREW_PREFIX"
    installer="$(mktemp)"
    if fetch_file https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh "$installer"; then
        if ! NONINTERACTIVE=1 /bin/bash "$installer"; then
            log "warning: Homebrew install failed; continuing without it"
        fi
    else
        log "warning: could not download Homebrew installer; continuing without it"
    fi
    rm -f "$installer"
fi

if [ -x "$HOMEBREW_PREFIX/bin/brew" ]; then
    for formula in kubectl helm; do
        if [ ! -x "$HOMEBREW_PREFIX/bin/$formula" ]; then
            log "installing $formula via Homebrew"
            if ! "$HOMEBREW_PREFIX/bin/brew" install "$formula"; then
                log "warning: Homebrew install of $formula failed"
            fi
        fi
    done
fi

if [ ! -x "$JAVA_HOME/bin/java" ] && command -v curl >/dev/null 2>&1; then
    log "installing Temurin JDK 21 into $JAVA_HOME"
    archive="$(mktemp)"
    extract="$(mktemp -d)"
    if fetch_file "https://api.adoptium.net/v3/binary/latest/21/ga/linux/x64/jdk/hotspot/normal/eclipse" "$archive"; then
        if tar -xzf "$archive" -C "$extract"; then
            jdk_dir="$(find "$extract" -mindepth 1 -maxdepth 1 -type d | head -1)"
            if [ -n "$jdk_dir" ]; then
                rm -rf "$JAVA_HOME"
                mv "$jdk_dir" "$JAVA_HOME"
            fi
        else
            log "warning: could not extract Temurin JDK"
        fi
    else
        log "warning: could not download Temurin JDK"
    fi
    rm -rf "$extract" "$archive"
fi

export PATH="$JAVA_HOME/bin:$HOMEBREW_PREFIX/bin:$PATH"
SDKMANAGER="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
if [ ! -x "$SDKMANAGER" ] && command -v curl >/dev/null 2>&1; then
    log "installing Android command-line tools into $ANDROID_HOME"
    tools_zip="$(mktemp)"
    tools_tmp="$(mktemp -d)"
    if fetch_file "https://dl.google.com/android/repository/commandlinetools-linux-13114758_latest.zip" "$tools_zip"; then
        mkdir -p "$ANDROID_HOME/cmdline-tools"
        if unzip -q "$tools_zip" -d "$tools_tmp"; then
            rm -rf "$ANDROID_HOME/cmdline-tools/latest"
            mv "$tools_tmp/cmdline-tools" "$ANDROID_HOME/cmdline-tools/latest"
        else
            log "warning: could not extract Android command-line tools"
        fi
    else
        log "warning: could not download Android command-line tools"
    fi
    rm -rf "$tools_tmp" "$tools_zip"
fi

SDKMANAGER="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
if [ -x "$SDKMANAGER" ]; then
    touch "$ANDROID_USER_HOME/repositories.cfg"
    proxy_args=()
    if [ -n "${HTTP_PROXY:-}" ]; then
        proxy_args=(--proxy=http --proxy_host=egress-proxy.base.svc.cluster.local --proxy_port=3129)
    fi
    have_platform="$(find "$ANDROID_HOME/platforms" -mindepth 1 -maxdepth 1 2>/dev/null | head -1)"
    have_build_tools="$(find "$ANDROID_HOME/build-tools" -mindepth 1 -maxdepth 1 2>/dev/null | head -1)"
    if [ ! -x "$ANDROID_HOME/platform-tools/adb" ] || [ -z "$have_platform" ] || [ -z "$have_build_tools" ]; then
        log "installing Android SDK packages"
        yes | "$SDKMANAGER" "${proxy_args[@]}" --licenses >/dev/null 2>&1 || true
        listing="$("$SDKMANAGER" "${proxy_args[@]}" --list 2>/dev/null || true)"
        latest_platform="$(printf '%s\n' "$listing" | sed -n 's/^[[:space:]]*\(platforms;android-[0-9][0-9.]*\)[[:space:]].*/\1/p' | sort -V | tail -1)"
        latest_build_tools="$(printf '%s\n' "$listing" | sed -n 's/^[[:space:]]*\(build-tools;[0-9][0-9.]*\)[[:space:]].*/\1/p' | sort -V | tail -1)"
        [ -n "$latest_platform" ] || latest_platform="platforms;android-37.0"
        [ -n "$latest_build_tools" ] || latest_build_tools="build-tools;37.0.0"
        if ! "$SDKMANAGER" "${proxy_args[@]}" "platform-tools" "$latest_platform" "$latest_build_tools"; then
            log "warning: Android SDK package install failed"
        fi
        yes | "$SDKMANAGER" "${proxy_args[@]}" --licenses >/dev/null 2>&1 || true
    fi
fi

if [ -n "${GH_TOKEN:-}" ] && command -v gh >/dev/null 2>&1; then
    if ! gh auth setup-git >/dev/null 2>&1; then
        log "warning: gh auth setup-git failed"
    fi
fi

if [ -f /opt/opencode/skills/cluster-security-review/SKILL.md ]; then
    mkdir -p "$HOME/.config/opencode/skills/cluster-security-review"
    cp -f /opt/opencode/skills/cluster-security-review/SKILL.md \
        "$HOME/.config/opencode/skills/cluster-security-review/SKILL.md"
    chmod 0644 "$HOME/.config/opencode/skills/cluster-security-review/SKILL.md"
fi

git config --global --add safe.directory '*' 2>/dev/null || log "warning: could not configure git safe.directory"
