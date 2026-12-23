#!/usr/bin/env bash
# Manage the on-demand Android emulator Deployment from the OpenCode sandbox.
#
# Usage: android-emulator <up|down|status> [options]
#
# Options:
#   --namespace NAME    Kubernetes namespace (default: apps-privileged)
#   --deployment NAME   Deployment name (default: android-emulator)
#   --address HOST:PORT ADB service address (default:
#                       android-emulator.apps-privileged.svc.cluster.local:5555)
#   --timeout SECONDS   Startup/shutdown timeout (default: 300)
set -euo pipefail

NAMESPACE="${ANDROID_EMULATOR_NAMESPACE:-apps-privileged}"
DEPLOYMENT="${ANDROID_EMULATOR_DEPLOYMENT:-android-emulator}"
ADDRESS="${ANDROID_EMULATOR_ADDRESS:-android-emulator.apps-privileged.svc.cluster.local:5555}"
BOOT_TIMEOUT="${ANDROID_EMULATOR_BOOT_TIMEOUT:-300}"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}"
ADB="${ADB:-$SDK/platform-tools/adb}"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

if [ "$#" -eq 0 ]; then
  usage >&2
  exit 2
fi
case "$1" in
  up|down|status) COMMAND="$1"; shift ;;
  -h|--help|help) usage; exit 0 ;;
  *) echo "Unknown command: $1" >&2; usage >&2; exit 1 ;;
esac
while [ "$#" -gt 0 ]; do
  case "$1" in
    --namespace)
      [ "$#" -ge 2 ] || { echo "--namespace requires a value" >&2; exit 1; }
      NAMESPACE="$2"
      shift 2
      ;;
    --deployment)
      [ "$#" -ge 2 ] || { echo "--deployment requires a value" >&2; exit 1; }
      DEPLOYMENT="$2"
      shift 2
      ;;
    --address)
      [ "$#" -ge 2 ] || { echo "--address requires a value" >&2; exit 1; }
      ADDRESS="$2"
      shift 2
      ;;
    --timeout)
      [ "$#" -ge 2 ] || { echo "--timeout requires a value" >&2; exit 1; }
      BOOT_TIMEOUT="$2"
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done
if ! [[ "$BOOT_TIMEOUT" =~ ^[0-9]+$ ]]; then
  echo "--timeout must be a number of seconds" >&2
  exit 1
fi

wait_for_boot() {
  local deadline=$((SECONDS + BOOT_TIMEOUT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    "$ADB" connect "$ADDRESS" >/dev/null 2>&1 || true
    if [ "$("$ADB" -s "$ADDRESS" get-state 2>/dev/null || true)" = "device" ]; then
      if [ "$("$ADB" -s "$ADDRESS" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)" = "1" ]; then
        echo "Emulator ready: $ADDRESS"
        return 0
      fi
    fi
    sleep 3
  done
  echo "Timed out waiting for $ADDRESS to finish booting" >&2
  return 1
}

case "$COMMAND" in
  up)
    kubectl -n "$NAMESPACE" scale deployment/"$DEPLOYMENT" --replicas=1
    kubectl -n "$NAMESPACE" rollout status deployment/"$DEPLOYMENT" --timeout="${BOOT_TIMEOUT}s"
    wait_for_boot
    ;;
  down)
    kubectl -n "$NAMESPACE" scale deployment/"$DEPLOYMENT" --replicas=0
    kubectl -n "$NAMESPACE" rollout status deployment/"$DEPLOYMENT" --timeout="${BOOT_TIMEOUT}s"
    "$ADB" disconnect "$ADDRESS" >/dev/null 2>&1 || true
    echo "Emulator stopped"
    ;;
  status)
    kubectl -n "$NAMESPACE" get deployment "$DEPLOYMENT" -o wide
    kubectl -n "$NAMESPACE" get pods -l app="$DEPLOYMENT" -o wide
    "$ADB" devices -l
    ;;
esac
