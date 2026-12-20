#!/usr/bin/env bash
# Run from app/. Use only committed files, local dependencies and a new cluster.
set -euo pipefail
test -f umbrella_apps.exs
x=$(realpath "$(dirname "$0")")
source "$x/postgres.sh"
[[ $GB_VECTOR == 1 ]] || exit 1
unset MIX_BUILD_ROOT MIX_DEPS_PATH GOODBASE_EXCLUDE_APPS BRANCH_DB PHX_SERVER
export MIX_ENV=test GOODBASE_APPS=all MIX_TEST_PARTITION="_combined_$$" HEX_OFFLINE=1
export ERL_FLAGS="${ERL_FLAGS:-+S 5:4}" GOODBASE_BUILD_ID=fixture-app-packages
export MIX_BUILD_PATH="$pg/repository/app/_build/test"
mkdir -p "$MIX_BUILD_PATH/lib"
git rev-parse HEAD
git -C .. archive HEAD | tar -xC "$pg/repository"
cp -a --reflink=auto deps "$pg/repository/app/"
cp _build/{esbuild-*,tailwind-*} "$pg/repository/app/_build/"
if [[ -n ${GB_DEP_SEED:-} ]]; then
  for source in "$GB_DEP_SEED"/*; do
    name=$(basename "$source")
    [[ $name != goodbase* && -d deps/$name ]] || continue
    cp -a --reflink=auto "$source" "$MIX_BUILD_PATH/lib/"
  done
fi
if [[ -n ${GB_PLT_SEED:-} ]]; then
  mkdir -p "$pg/repository/app/priv/plts"
  cp "$GB_PLT_SEED"/dialyzer.plt{,.hash} "$pg/repository/app/priv/plts/"
fi
cd "$pg/repository"
# This file mode test expects the ordinary developer umask.
(umask 022; just test-scripts)
cd app
db="goodbase_test$MIX_TEST_PARTITION"
createdb --template=template0 --locale="${GB_TEST_LOCALE:-en_US.utf8}" "$db"
psql -X -v ON_ERROR_STOP=1 "$db" <<SQL
CREATE EXTENSION vector;
SQL
# Repo.start_link(database: ...) must be able to switch to the restore database.
cat >config/user_app.runtime.exs <<'CONFIG'
import Config

config :goodbase, GoodBase.Repo,
  hostname: "localhost",
  port: System.fetch_env!("PGPORT") |> String.to_integer(),
  username: "postgres",
  password: System.fetch_env!("PGPASSWORD"),
  ssl: [
    verify: :verify_peer,
    cacertfile: System.fetch_env!("PGSSLROOTCERT"),
    server_name_indication: ~c"localhost"
  ]
CONFIG
mix ecto.migrate >"$pg/migrate.log"
(cd apps/goodbase_search && mix ecto.migrate --migrations-path priv/vector_migrations)
if (( $# )); then
  mix test "$@"
else
  (cd ..; just check-all)
fi
