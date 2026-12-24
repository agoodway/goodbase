#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
unset DATABASE_URL GOODBASE_EXCLUDE_APPS PGHOSTADDR PGSERVICE
export MIX_ENV=test GOODBASE_APPS=goodbase,goodbase_web
export PGHOST=localhost PGUSER=postgres PGPASSWORD=postgres PGPORT=5432
export BRANCH_DB="hooks_${BASHPID}_${RANDOM}"
export ERL_FLAGS="${ERL_FLAGS:-+S 4:4}"

run_isolated() (
  export MIX_TEST_PARTITION="$1"
  shift
  db="goodbase_${BRANCH_DB}_test${MIX_TEST_PARTITION}"
  echo "Running $MIX_TEST_PARTITION on $db"
  createdb "$db"
  trap 'dropdb "$db"' EXIT
  psql -X -v ON_ERROR_STOP=1 -d postgres -c "ALTER DATABASE \"$db\" SET timezone='Etc/UTC'"

  EXPECTED_DB="$db" mix run --no-start -e '
    cfg = GoodBase.Repo.config()
    unless cfg[:database] == System.fetch_env!("EXPECTED_DB") and
             cfg[:hostname] == "localhost" and (cfg[:port] || 5432) == 5432 do
      raise "expected the disposable local hooks database"
    end
  '
  mix ecto.migrate --quiet
  "$@" --no-color | awk '
    { print }
    /^Result: 1 passed(, [0-9]+ excluded)?$/ { passed = 1 }
    /^[0-9]+ tests?, 0 failures(, [0-9]+ excluded)?$/ { passed = ($1 - $5 == 1) }
    END {
      if (!passed) {
        print "Expected exactly one passing isolated test" > "/dev/stderr"
        exit 1
      }
    }
  '
)

run_isolated _hooks4a_race_01 mix test apps/goodbase/test/goodbase/hook_adoption/accounts_test.exs
run_isolated _hooks_peer elixir --sname "hooks_origin_${BASHPID}" -S mix test \
  apps/goodbase/test/goodbase/hooks/cluster_test.exs
