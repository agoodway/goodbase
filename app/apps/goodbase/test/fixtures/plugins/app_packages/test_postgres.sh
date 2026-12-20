#!/usr/bin/env bash
x=$(realpath "$(dirname "$0")")
source "$x/postgres.sh"
[[ $(psql -XAt postgres -c "SHOW timezone") == UTC ]]
if PGHOST=127.0.0.1 psql -XAt postgres -c 'SELECT 1' 2>"$pg/mismatch"; then exit 1; fi
grep -F 'does not match host name' "$pg/mismatch"
