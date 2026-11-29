#!/usr/bin/env bash

set -euo pipefail
overall_exit=0

run_module() {
    local name="$1" script="$2" module_exit=0

    echo "[$(date -Is)] Starting module: $name"
    bash "$script" || module_exit=$?
    echo "[$(date -Is)] Finished module: $name (exit code $module_exit)"

    if (( module_exit != 0 )); then
        echo "[$(date -Is)] ERROR: Module $name failed with exit code $module_exit" >&2
        overall_exit=1
    fi
}

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)" || exit 1

run_module database "$script_dir/backup-db.sh"
run_module gdrive "$script_dir/backup-gdrive.sh"

exit "$overall_exit"
