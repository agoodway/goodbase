#!/usr/bin/env bash
# Exercise an assembled release with disposable roles, without opening an HTTP or database port.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../../../.."
export ERL_FLAGS="${ERL_FLAGS:-+S 3:3}" GOODBASE_APPS=goodbase,goodbase_web,goodbase_runtime MIX_ENV=prod
mix release goodbase --overwrite
static=( "$PWD"/_build/prod/rel/goodbase/lib/goodbase_web-*/priv/static )
test "${#static[@]}" -eq 1
(cd apps/goodbase_web && mix phx.digest priv/static --output "${static[0]}")

tmp=$(mktemp -d /tmp/gb-release.XXXXXXXX)
cleanup() {
  if [[ -f "$tmp/data/postmaster.pid" ]]; then
    pg_ctl -D "$tmp/data" -m immediate -w stop
  fi
  find "$tmp" -depth -delete
}
trap cleanup EXIT
trap 'exit 1' INT TERM
initdb -D "$tmp/data" -U postgres --auth-local=trust --auth-host=reject --no-sync >/dev/null
pg_ctl -D "$tmp/data" -l "$tmp/database.log" -o "-h '' -k $tmp -p 5432" -w start
env -i PATH="$PATH" LANG=C.UTF-8 HOME="$tmp" PGHOST="$tmp" ERL_FLAGS="$ERL_FLAGS" \
  SECRET_KEY_BASE="$(openssl rand -hex 48)" MAILER_ADAPTER=disabled RELEASE_DISTRIBUTION=none \
  GOODBASE_RUNTIME=1 DATABASE_URL=ecto://postgres@localhost/postgres \
  GB_RELEASE_FIXTURE="$PWD/apps/goodbase_runtime/test/acceptance/release_helper.exs" \
  _build/prod/rel/goodbase/bin/goodbase eval 'Code.require_file(System.fetch_env!("GB_RELEASE_FIXTURE"))'
