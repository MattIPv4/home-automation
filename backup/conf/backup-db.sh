#!/usr/bin/env bash

set -euo pipefail
overall_exit=0

# Store the run timestamp
timestamp=$(date +%Y-%m-%d_%H-%M-%S)

# Store the S3 path to use for the bucket
s3="${S3_BUCKET:-}"
if [ -n "${S3_DIRECTORY:-}" ]; then
    s3="$s3/$S3_DIRECTORY"
fi
s3="$s3/db/$timestamp"

# Create a fresh backup directory
directory="/opt/backup/db"
mkdir -p "$directory"
rm -rf "${directory:?}"/*

# Read in all the databases available
databases=$(psql -qtAc "SELECT datname FROM pg_database WHERE datistemplate = false;")

# Loop through each database and dump it
for db in $databases; do
    echo "Dumping database: $db"
    mkdir -p "$directory/$db"

    set +e;
    (
        set -e;
        database_exit=0

        # Read in all the tables in the database
        tables=$(psql -d "$db" -qtAc "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public';")

        # Loop through each table and dump it
        for table in $tables; do
            echo "Dumping table: $db/$table"
            
            set +e;
            (
                set -e;

                # Generate the raw SQL dump for the table
                pg_dump --clean --if-exists --no-owner --no-acl --schema=public --table="$table" --format=plain --file="$directory/$db/$table.sql" "$db"

                # Compress the dumped table
                tar --create --gzip --file="$directory/$db/$table.sql.tar.gz" --directory="$directory/$db" "$table.sql"
                rm "$directory/$db/$table.sql"

                # Upload the compressed table to S3
                if [ -n "${S3_BUCKET:-}" ] && [ -n "${S3_ACCESS_KEY:-}" ] &&
                   [ -n "${S3_SECRET_KEY:-}" ] && [ -n "${S3_ENDPOINT:-}" ]; then
                    s3cmd put --host-bucket="%(bucket)s.$S3_ENDPOINT" --access_key="$S3_ACCESS_KEY" --secret_key="$S3_SECRET_KEY" --quiet --acl-private "$directory/$db/$table.sql.tar.gz" "s3://$s3/$db/$table.sql.tar.gz"
                fi
            )

            if [ "$?" != "0" ]; then
                echo "Failed to dump table: $db/$table" >&2
                database_exit=1
            fi
            set -e;
        done
        exit "$database_exit"
    )

    if [ "$?" != "0" ]; then
        echo "Failed to dump database: $db" >&2
        overall_exit=1
    fi
    set -e;
done

echo "Backup completed"
exit "$overall_exit"
