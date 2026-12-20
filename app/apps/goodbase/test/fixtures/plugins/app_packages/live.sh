#!/usr/bin/env bash
# Run from app/ with a fetched dependency tree. No external providers.
set -euo pipefail
x=$(realpath "$(dirname "$0")")
source "$x/postgres.sh"
[[ $GB_VECTOR == 1 ]] || { echo 'BLOCKED: vector unavailable' >&2; exit 1; }
unset MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH BRANCH_DB PHX_SERVER SEARCH_REAL_PROVIDER_TEST
export MIX_ENV=test GOODBASE_APPS=all MIX_TEST_PARTITION=b$$
export DATABASE_URL="postgres://postgres:$PGPASSWORD@localhost:$PGPORT/gb_gate"
mkdir "$pg/app"
rsync -a --exclude /_build --exclude /vendor --exclude '/.env*' --exclude /user_apps.exs \
  --exclude '/config/user_app*.exs' --exclude /priv/plts ./ "$pg/app/"
cd "$pg/app"
cp "$x/repo.exs.in" config/user_app.runtime.exs
createdb gb_gate
psql -X -v ON_ERROR_STOP=1 gb_gate <<SQL
CREATE EXTENSION vector;
SQL
mix compile --warnings-as-errors
mix run --no-start -e ':ok = GoodBase.Release.migrate()' >"$pg/migrate.log"
(cd apps/goodbase_search && mix ecto.migrate --migrations-path priv/vector_migrations)
mix test apps/goodbase_search/test/vectors_test.exs
