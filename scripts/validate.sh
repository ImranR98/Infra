#!/bin/bash
# DESC: Validate one target. See scripts/validate.py for the checks.
set -euo pipefail

script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
exec python3 "$script_dir/validate.py" "$@"
