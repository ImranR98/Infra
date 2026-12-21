#!/bin/bash
# Shared Renovate defaults for the scheduled CronJob and local script.
# Sourced by renovate-run.sh (in-cluster) and scripts/renovate.sh (local).

export RENOVATE_PLATFORM="${RENOVATE_PLATFORM:-github}"
export RENOVATE_AUTODISCOVER="${RENOVATE_AUTODISCOVER:-false}"
export RENOVATE_ONBOARDING="${RENOVATE_ONBOARDING:-false}"
export RENOVATE_REQUIRE_CONFIG="${RENOVATE_REQUIRE_CONFIG:-required}"

if [ -z "${RENOVATE_CACHE_TTL_OVERRIDE:-}" ]; then
    # shellcheck disable=SC2089 # JSON literal, not shell quoting
    RENOVATE_CACHE_TTL_OVERRIDE='{"datasource-docker-hub-cache":10080}'
fi
# shellcheck disable=SC2090 # JSON literal, not shell quoting
export RENOVATE_CACHE_TTL_OVERRIDE

# Docker Hub caps anonymous tag pagination at 1,000 tags; page 11 returns 403
# and Renovate then falls back to the registry tag list. Stop at the last page
# that answers instead of triggering that fallback. dockerMaxPages is
# globalOnly, so it must be set through the environment.
export RENOVATE_DOCKER_MAX_PAGES="${RENOVATE_DOCKER_MAX_PAGES:-10}"
export LOG_LEVEL="${LOG_LEVEL:-info}"
