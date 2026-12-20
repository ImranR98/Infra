#!/bin/bash
# DESC: Run Renovate manually for apps, Infra, or both — opens update PRs on
# GitHub. The scheduled runner is the pure renovate-daily CronJob.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"
# shellcheck disable=SC1091
. "$INFRA_ROOT/scripts/repos.sh"

selection=all
if [ $# -gt 0 ]; then
    case "$1" in
        apps | infra | all) selection="$1"; shift ;;
        clear-cache | --clear-cache) selection=clear-cache; shift ;;
        --*) ;;
        *) echo "Error: unknown selection '$1'." >&2; exit 1 ;;
    esac
fi

if [ "$selection" = "clear-cache" ]; then
    cache_dir="${RENOVATE_CACHE_DIR:-$HOME/.cache/infra-renovate}"
    rm -rf -- "$cache_dir/renovate"
    echo "Cleared Renovate package cache: $cache_dir/renovate"
    exit 0
fi

case "$selection" in
    apps) repos="$APP_REPOS" ;;
    infra) repos="$INFRA_REPO" ;;
    all) repos="$APP_REPOS,$INFRA_REPO" ;;
esac

export RENOVATE_TOKEN="$RENOVATE_GITHUB_TOKEN"
if [ -n "${DOCKERHUB_USER:-}" ] && [ -n "${DOCKERHUB_TOKEN:-}" ]; then
    RENOVATE_HOST_RULES="$(node -e 'console.log(JSON.stringify([{matchHost:"docker.io",hostType:"docker",username:process.env.DOCKERHUB_USER,password:process.env.DOCKERHUB_TOKEN}]))')"
    export RENOVATE_HOST_RULES
fi
export RENOVATE_REPOSITORIES="$repos"
export RENOVATE_ONBOARDING=false
export RENOVATE_REQUIRE_CONFIG=required

if [ -z "${RENOVATE_CACHE_TTL_OVERRIDE:-}" ]; then
    # shellcheck disable=SC2089 # JSON literal, not shell quoting
    printf -v RENOVATE_CACHE_TTL_OVERRIDE '%s' '{"datasource-docker-hub-cache":10080}'
fi
# shellcheck disable=SC2090 # JSON literal, not shell quoting
export RENOVATE_CACHE_TTL_OVERRIDE
export RENOVATE_DOCKER_MAX_PAGES="${RENOVATE_DOCKER_MAX_PAGES:-10}"
export LOG_LEVEL="${LOG_LEVEL:-info}"

GIT_NAME="$(git -C "$INFRA_ROOT" config user.name 2>/dev/null || true)"
GIT_EMAIL="$(git -C "$INFRA_ROOT" config user.email 2>/dev/null || true)"
if [ -n "$GIT_NAME" ] && [ -n "$GIT_EMAIL" ]; then
    export RENOVATE_GIT_AUTHOR="$GIT_NAME <$GIT_EMAIL>"
fi

# Renovate's auto-commits must not use the machine's personal git signing setup.
_orig_home="$HOME"
export npm_config_cache="${npm_config_cache:-$_orig_home/.npm}"
export RENOVATE_CACHE_DIR="${RENOVATE_CACHE_DIR:-$_orig_home/.cache/infra-renovate}"
HOME="$(mktemp -d)"
export HOME
trap 'rm -rf "$HOME"' EXIT
mkdir -p "$RENOVATE_CACHE_DIR"

renovate_version="$(sed -n 's|.*image: renovate/renovate:\([0-9][0-9.]*\).*|\1|p' \
    "$INFRA_ROOT/targets/srv0/chart/templates/base/services/renovate.yaml" | head -1)"
npx --yes -p "renovate@${renovate_version}" renovate "$@"
