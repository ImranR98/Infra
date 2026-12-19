#!/bin/bash
# state-restore.sh — manual restore for the D4TA state snapshots.
#
# Usage:
#   state-restore.sh list
#   state-restore.sh restore [snapshot] [--live]
#   state-restore.sh db <ns/pvc> [snapshot]
#   state-restore.sh compose <srv0|vps0> [snapshot] [--live]
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

STATE_BACKUP_DIR="${STATE_BACKUP_DIR:-$INFRA_ROOT/state_backups}"
SNAP_ROOT="$STATE_BACKUP_DIR/snapshots"
LATEST="$STATE_BACKUP_DIR/latest"
SSH_KEY_FILE="${SSH_KEY_FILE:-$HOME/.ssh/id_ed25519}"
KNOWN_HOSTS="${KNOWN_HOSTS:-$HOME/.ssh/known_hosts}"
VPS0_HOST="${VPS0_HOST:-$(config_env srv0 PUBLIC_EXPOSURE_HOST 2>/dev/null || true)}"
VPS0_USER="${VPS0_USER:-root}"
VPS0_STATE_DIR="${VPS0_STATE_DIR:-/root/infra_state/compose_live_state}"

snapshot_arg() {
    local arg="${1:-latest}" target
    if [ "$arg" = latest ] || [ -z "$arg" ]; then
        target="$(readlink -f "$LATEST")"
    else
        target="$SNAP_ROOT/$arg"
    fi
    [ -d "$target" ] || { echo "Snapshot not found: ${arg:-latest}" >&2; exit 1; }
    printf '%s' "$target"
}

list_snapshots() {
    [ -d "$SNAP_ROOT" ] || return 0
    find "$SNAP_ROOT" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -r
}

restore_snapshot() {
    local snapshot="$1" live="$2" snap stage
    snap="$(snapshot_arg "$snapshot")"
    stage="$(mktemp -d "${TMPDIR:-/tmp}/state-restore.XXXXXX")"
    rsync -a "$snap/" "$stage/"
    echo "Staged snapshot: $stage"
    echo "App data: $stage/app-data"
    echo "DB dumps: $stage/db-dumps"
    echo "Compose: $stage/compose"
    if [ "$live" = true ]; then
        rsync -a --delete "$stage/app-data/" "$K3S_STATE_DIR/app-data/"
        echo "Restored app-data to $K3S_STATE_DIR/app-data"
        echo "Restore DBs with: $0 db <ns/pvc> $snapshot"
    fi
}

restore_db() {
    local target="$1" snapshot="$2" snap stage
    snap="$(snapshot_arg "$snapshot")"
    [ -d "$snap/db-dumps/$target" ] || {
        echo "No DB dump for $target in $(basename "$snap")" >&2
        exit 1
    }
    stage="$(mktemp -d "${TMPDIR:-/tmp}/state-restore-db.XXXXXX")"
    rsync -a "$snap/db-dumps/$target/" "$stage/"
    echo "Staged DB dump: $stage"
    if [ -f "$stage/postgres.dump" ]; then
        echo "Postgres: stop the app, then pg_restore --clean --if-exists -U <user> -d <db> $stage/postgres.dump"
        echo "After a restore, verify/reset sequences; a stale sequence surfaces as duplicate-key errors."
    else
        find "$stage" -type f -printf 'SQLite: %p\n'
        echo "Stop the owning app before copying a SQLite file into place."
    fi
}

restore_compose() {
    local target="$1" snapshot="$2" live="$3" snap stage
    snap="$(snapshot_arg "$snapshot")"
    [ -d "$snap/compose/$target" ] || {
        echo "No compose state for $target in $(basename "$snap")" >&2
        exit 1
    }
    stage="$(mktemp -d "${TMPDIR:-/tmp}/state-restore-compose.XXXXXX")"
    rsync -a "$snap/compose/$target/" "$stage/"
    echo "Staged compose state: $stage"
    [ "$live" = true ] || return 0
    case "$target" in
        srv0)
            rsync -a --delete "$stage/" "$COMPOSE_STATE_DIR/"
            echo "Restored srv0 compose state to $COMPOSE_STATE_DIR"
            ;;
        vps0)
            : "${VPS0_HOST:?Set VPS0_HOST or PUBLIC_EXPOSURE_HOST in config/srv0/compose.env}"
            rsync -a --delete -e "ssh -i '$SSH_KEY_FILE' -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile='$KNOWN_HOSTS'" \
                "$stage/" "$VPS0_USER@$VPS0_HOST:$VPS0_STATE_DIR/"
            echo "Restored vps0 compose state to $VPS0_HOST:$VPS0_STATE_DIR"
            ;;
        *)
            echo "Unknown compose target: $target" >&2
            exit 1
            ;;
    esac
}

action="${1:-list}"
shift || true
live=false
snapshot=latest

case "$action" in
    list | snapshots)
        list_snapshots
        ;;
    restore)
        for arg in "$@"; do
            case "$arg" in
                --live) live=true ;;
                *) snapshot="$arg" ;;
            esac
        done
        restore_snapshot "$snapshot" "$live"
        ;;
    db)
        target="${1:?usage: state-restore.sh db <ns/pvc> [snapshot]}"
        restore_db "$target" "${2:-latest}"
        ;;
    compose)
        target="${1:?usage: state-restore.sh compose <srv0|vps0> [snapshot] [--live]}"
        shift
        for arg in "$@"; do
            case "$arg" in
                --live) live=true ;;
                *) snapshot="$arg" ;;
            esac
        done
        restore_compose "$target" "$snapshot" "$live"
        ;;
    *)
        echo "Usage: state-restore.sh <list|restore|db|compose>" >&2
        exit 1
        ;;
esac
