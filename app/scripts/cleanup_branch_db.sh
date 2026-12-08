#!/usr/bin/env bash
# Require a saved branch id so cleanup cannot drop the main checkout’s databases.
set -euo pipefail

cd "$(dirname "$0")/.."

source scripts/branch_db_env.sh
branch_id=$(read_branch_db)
if [ -z "$branch_id" ]; then
  echo "No saved BRANCH_DB; skipping database cleanup"
  exit 0
fi

export PGUSER="${PGUSER:-postgres}"
export PGPASSWORD="${PGPASSWORD:-postgres}"
export PGHOST="${PGHOST:-localhost}"

# MIX_TEST_PARTITION runs leave <test database><N> databases behind.
partition_dbs=$(psql -d postgres -tA -v ON_ERROR_STOP=1 -c \
  "SELECT datname FROM pg_database WHERE datname ~ '^${DB_PREFIX}_${branch_id}_test[0-9]+\$' ORDER BY datname") || partition_dbs=""

for db in "${DB_PREFIX}_${branch_id}_dev" "${DB_PREFIX}_${branch_id}_test" $partition_dbs; do
  echo "Dropping $db"
  dropdb --if-exists --force "$db"
done
