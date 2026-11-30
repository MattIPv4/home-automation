#!/usr/bin/env bash

set -euo pipefail
overall_exit=0

# Parse the command line flags, passing them through to rclone
dry_run=false
rclone_args=()
for arg in "$@"; do
    case "$arg" in
        --dry-run) dry_run=true; rclone_args+=(--dry-run) ;;
        -v|--verbose) rclone_args+=(--verbose) ;;
        *) echo "Unsupported argument: $arg" >&2; exit 2 ;;
    esac
done

# Store the run date for the archive folder, and a suffix for files archived more than once a day
date_stamp=$(date -u +%Y-%m-%d)
archive_suffix=".$(date -u +%H%M%S%N)"

# Read in all the configured accounts
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
config_dir="${GDRIVE_CONFIG_DIR:-$script_dir/gdrive}"
mapfile -t entries < "$config_dir/accounts.conf"

# Loop through each account and back it up
declare -A seen_remotes=()
for entry in "${entries[@]}"; do
    # Skip comments and blank lines
    if [[ "$entry" =~ ^[[:space:]]*(#|$) ]]; then
        continue
    fi

    # Validate the account configuration, which is in the format: rclone_remote|destinations|retention_days
    IFS='|' read -r name destinations days <<< "$entry"
    if [[ ! "$name" =~ ^[a-zA-Z0-9_-]+$ || "$name" = backup_service_s3 ||
          ! "$destinations" =~ ^(local|s3|local,s3|s3,local)$ ||
          ! "$days" =~ ^[1-9][0-9]{0,4}$ ]]; then
        echo "Invalid account configuration: $entry" >&2
        overall_exit=1
        continue
    fi
    if [ -n "${seen_remotes[$name]:-}" ]; then
        echo "Duplicate account configuration: $name" >&2
        overall_exit=1
        continue
    fi
    seen_remotes["$name"]=1

    echo "Backing up account: $name"

    set +e;
    (
        set -e;
        account_exit=0

        # Use the account's filter file if there is one, removing newly excluded files from the mirror
        filter="$config_dir/$name.filter"
        filter_args=()
        if [ -e "$filter" ]; then
            if [ ! -f "$filter" ] || [ ! -r "$filter" ]; then
                echo "Cannot read filter: $filter" >&2
                exit 1
            fi
            echo "Using filter: $filter"
            filter_args+=(--filter-from "$filter")
        fi
        filter_args+=(--delete-excluded)

        # Drive exports only one format per native file, so combine a read-only view per format
        # The union exposes all the exports side-by-side, and deduplicates regular files by path
        upstreams=""
        for formats in docx,xlsx,pptx odt,ods,odp pdf svg; do
            upstreams+="\"$name,export_formats='$formats'::ro\" "
        done
        upstreams="${upstreams% }"

        # Loop through each destination and sync the account to it
        IFS=',' read -r -a selections <<< "$destinations"
        for selection in "${selections[@]}"; do
            echo "Syncing account to destination: $name -> $selection"

            set +e;
            (
                set -e;
                destination_exit=0

                # Store the destination path for the account
                if [ "$selection" = local ]; then
                    destination="/opt/backup/gdrive/$name"
                else
                    if [ -z "${S3_BUCKET:-}" ] || [ -z "${S3_ACCESS_KEY:-}" ] ||
                       [ -z "${S3_SECRET_KEY:-}" ] || [ -z "${S3_ENDPOINT:-}" ]; then
                        echo "S3 destination requires S3_BUCKET, S3_ACCESS_KEY, S3_SECRET_KEY and S3_ENDPOINT" >&2
                        exit 1
                    fi

                    # Configure an rclone remote for S3 via the environment, keeping credentials out of the arguments
                    # This is scoped to this subshell, so does not leak into other destinations
                    endpoint="$S3_ENDPOINT"
                    if [[ "$endpoint" != http://* && "$endpoint" != https://* ]]; then
                        endpoint="https://$endpoint"
                    fi
                    export RCLONE_CONFIG_BACKUP_SERVICE_S3_TYPE=s3
                    export RCLONE_CONFIG_BACKUP_SERVICE_S3_PROVIDER=Other
                    export RCLONE_CONFIG_BACKUP_SERVICE_S3_ENV_AUTH=false
                    export RCLONE_CONFIG_BACKUP_SERVICE_S3_ACCESS_KEY_ID="$S3_ACCESS_KEY"
                    export RCLONE_CONFIG_BACKUP_SERVICE_S3_SECRET_ACCESS_KEY="$S3_SECRET_KEY"
                    export RCLONE_CONFIG_BACKUP_SERVICE_S3_ENDPOINT="$endpoint"
                    export RCLONE_CONFIG_BACKUP_SERVICE_S3_FORCE_PATH_STYLE=false
                    export RCLONE_CONFIG_BACKUP_SERVICE_S3_NO_CHECK_BUCKET=true

                    destination="backup_service_s3:$S3_BUCKET"
                    if [ -n "${S3_DIRECTORY:-}" ]; then
                        destination="$destination/$S3_DIRECTORY"
                    fi
                    destination="$destination/gdrive/$name"
                fi

                # Sync the account to the mirror, moving deleted and changed files into today's archive
                # Native Google files have no size or hash, so --update skips them using modification times
                rclone sync :union: "$destination/Current/" \
                    --union-upstreams "$upstreams" --union-search-policy epall \
                    --backup-dir "$destination/Archive/$date_stamp/" \
                    --suffix "$archive_suffix" --suffix-keep-extension \
                    --drive-skip-dangling-shortcuts \
                    --stats 1m --stats-one-line --stats-log-level NOTICE \
                    --update "${filter_args[@]}" "${rclone_args[@]}"

                # Skip the retention purge if this is a dry run
                if [ "$dry_run" = true ]; then
                    echo "Skipping retention purge for dry run: $name -> $selection"
                    exit 0
                fi

                # Create the archive if needed, as listing a missing directory fails on the first run
                archive="$destination/Archive"
                rclone mkdir "$archive/" "${rclone_args[@]}"

                # Read in all the archive folders
                folders=$(rclone lsf "$archive/" --dirs-only "${rclone_args[@]}")

                # Store the retention cutoff date, which needs GNU date from coreutils as BusyBox date lacks relative dates
                cutoff=$(date -u -d "$days days ago" +%Y-%m-%d)

                # Loop through each archive folder and purge it if it has aged out
                # Archived files keep their original modification times, so check the folder date as well as --min-age
                while IFS= read -r folder; do
                    archive_day="${folder%/}"
                    if [ -z "$archive_day" ]; then
                        continue
                    fi

                    if [[ ! "$archive_day" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] ||
                       ! date -u -d "$archive_day" > /dev/null 2>&1; then
                        echo "Unexpected archive folder, leaving untouched: $archive/$folder" >&2
                        destination_exit=1
                        continue
                    fi

                    if [[ "$archive_day" < "$cutoff" ]]; then
                        echo "Purging archive folder: $archive/$archive_day"
                        if ! rclone delete "$archive/$archive_day/" --min-age "${days}d" --rmdirs "${rclone_args[@]}"; then
                            echo "Failed to purge archive folder: $archive/$archive_day" >&2
                            destination_exit=1
                        fi
                    fi
                done <<< "$folders"
                exit "$destination_exit"
            )

            if [ "$?" != "0" ]; then
                echo "Failed to sync account to destination: $name -> $selection" >&2
                account_exit=1
            fi
            set -e;
        done
        exit "$account_exit"
    )

    if [ "$?" != "0" ]; then
        echo "Failed to back up account: $name" >&2
        overall_exit=1
    fi
    set -e;
done

if [ "${#seen_remotes[@]}" = "0" ] && [ "$overall_exit" = "0" ]; then
    echo "No accounts configured"
fi

echo "Backup completed"
exit "$overall_exit"
