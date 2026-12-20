#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
release=$(realpath "${1:?core/web release directory}")
test -x "$release/bin/postdeploy"
root=$(mktemp -d /var/tmp/goodbase-adapters.XXXXXXXX)
cleanup() {
  if [[ -f "$root/db/postmaster.pid" ]]; then
    pg_ctl -D "$root/db" -m immediate -w stop
  fi
  rm -rf -- "$root"
}
trap cleanup EXIT
export PGHOST=127.0.0.1 PGPORT=49126 PGUSER=postgres
export PGPASSWORD=$(openssl rand -hex 24)
initdb --no-sync -U postgres -D "$root/db" -A scram-sha-256 --pwfile=<(echo "$PGPASSWORD") >/dev/null
pg_ctl -D "$root/db" -l "$root/postgres.log" -o "-h 127.0.0.1 -p $PGPORT -k $root" -w start
cp -aL "$release" "$root/release"
env -i LANG=C.UTF-8 HOME="$HOME" PATH="$PATH" TMPDIR="$root" MIX_BUILD_ROOT="$root/build" \
  PGHOST="$PGHOST" PGPORT="$PGPORT" PGUSER="$PGUSER" PGPASSWORD="$PGPASSWORD" \
  ERL_FLAGS='+S 4:4' PORT=49125 mix run -r test/rehearsal_helper.exs -e 'Rehearse.run()'
