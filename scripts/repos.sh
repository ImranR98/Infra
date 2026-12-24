#!/bin/bash
# DESC: Shared repository lists and local Renovate credentials. Sourced by
# renovate.sh and the renovate helpers so the app set and token are
# defined exactly once. The values live in config/srv0/values.yaml — the same
# values the scheduled renovate CronJob renders into its secret
# (gitignored; template: targets/srv0/config_template/values.yaml).
# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

_values_file="$INFRA_ROOT/config/srv0/values.yaml"
if [ -f "$_values_file" ]; then
    APP_REPOS="$(config_yaml srv0 .renovate.appRepos || true)"
    INFRA_REPO="$(config_yaml srv0 .renovate.infraRepo || true)"
    if [ -z "${RENOVATE_GITHUB_TOKEN:-}" ]; then
        RENOVATE_GITHUB_TOKEN="$(config_yaml srv0 .renovate.githubToken || true)"
    fi
    if [ -z "${DOCKERHUB_USER:-}" ]; then
        DOCKERHUB_USER="$(config_yaml srv0 .renovate.dockerhubUser || true)"
    fi
    if [ -z "${DOCKERHUB_TOKEN:-}" ]; then
        DOCKERHUB_TOKEN="$(config_yaml srv0 .renovate.dockerhubToken || true)"
    fi
fi

# Fall back to a token already available in the environment. Never print it.
if [ -z "${RENOVATE_GITHUB_TOKEN:-}" ]; then
    RENOVATE_GITHUB_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
fi

# shellcheck disable=SC2034
APP_REPOS="${APP_REPOS:-}"
# shellcheck disable=SC2034
INFRA_REPO="${INFRA_REPO:-}"
RENOVATE_GITHUB_TOKEN="${RENOVATE_GITHUB_TOKEN:-}"
DOCKERHUB_USER="${DOCKERHUB_USER:-}"
DOCKERHUB_TOKEN="${DOCKERHUB_TOKEN:-}"
export RENOVATE_GITHUB_TOKEN DOCKERHUB_USER DOCKERHUB_TOKEN
