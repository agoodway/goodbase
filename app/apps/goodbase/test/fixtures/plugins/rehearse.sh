#!/usr/bin/env bash
set -euo pipefail
export GOODBASE_BUILD_ID=fixture-rehearse
lifecycle=$PWD/apps/goodbase/test/fixtures/release/lifecycle.exs
f=apps/goodbase/test/fixtures/plugins
test -f "$f/host.sh"
root=$(mktemp -d)
export BRANCH_DB="p2a_$(git rev-parse --short=8 HEAD)_${BASHPID}" MIX_TEST_PARTITION=""
test_db="goodbase_${BRANCH_DB}_test"
db="${test_db}_release"
export PGHOST=localhost PGUSER=postgres PGPASSWORD=postgres
createdb "$db"
trap 'dropdb "$db"; rm -rf "$root"' EXIT
psql -X -v ON_ERROR_STOP=1 -d postgres -c "ALTER DATABASE \"$db\" SET timezone='Etc/UTC'"
createdb "$test_db"
trap 'dropdb "$test_db"; dropdb "$db"; rm -rf "$root"' EXIT
psql -X -v ON_ERROR_STOP=1 -d postgres -c "ALTER DATABASE \"$test_db\" SET timezone='Etc/UTC'"
bash "$f/package.sh" "$root/packages"
GOODBASE_TEST_PACKAGES="$root/packages" MIX_ENV=test mix test apps/goodbase/test/goodbase/plugins
GOODBASE_TEST_PACKAGES="$root/packages" MIX_ENV=test mix run --no-start "$f/invitation.exs"
if [[ -d apps/goodbase_webhooks ]]; then
  GOODBASE_APPS=goodbase,goodbase_web,goodbase_webhooks MIX_ENV=test mix test \
    apps/goodbase_webhooks/test/goodbase/webhooks/inbound/plugin_delivery_test.exs
fi
touch "$root/.plugin-rehearsal"
mkdir "$root/app"
rsync -a --exclude /_build --exclude /priv/plts --exclude '/.env*' --exclude '/config/user_app*.exs' --exclude /user_apps.exs ./ "$root/app/"
cd "$root/app"
export MIX_ENV=prod GOODBASE_APPS=goodbase,goodbase_web,shop MAILER_ADAPTER=disabled
export DATABASE_URL="postgres://postgres:postgres@localhost/$db"
export SECRET_KEY_BASE="$(openssl rand -hex 64)"
bash "$f/host.sh" "$root/packages"
bin=$PWD/_build/prod/rel/goodbase/bin
sql() { psql -XAt -v ON_ERROR_STOP=1 -d "$db" -c "$1"; }
release_eval() { (cd "$root"; "$bin/goodbase" eval "$1"); }
migrate() { (cd "$root"; "$bin/migrate"); }
expect_failure() { if "$@"; then echo "Unexpected success: $*" >&2; exit 1; fi; }
expect_error() {
  local reason=$1
  shift
  expect_failure "$@" > "$root/error" 2>&1
  grep -F "$reason" "$root/error" || { cat "$root/error"; exit 1; }
}
assert_deploy_lock() {
  coproc LOCKER { psql -XAtq -v ON_ERROR_STOP=1 -d "$db"; }
  local locker=$LOCKER_PID
  echo "SELECT pg_try_advisory_lock(hashtext('goodbase.plugins.deploy'));" >&"${LOCKER[1]}"
  read -r acquired <&"${LOCKER[0]}"
  test "$acquired" = t
  expect_error 'another plugin deployment is running' migrate
  expect_error 'another plugin deployment is running' release_eval "GoodBase.Release.rollback(GoodBase.Repo,$second)"
  echo '\q' >&"${LOCKER[1]}"
  wait "$locker"
  migrate
}
tenant_migration() {
  release_eval "Ecto.Migrator.with_repo(GoodBase.Repo, fn repo ->
    Ecto.Migrator.run(repo, Application.app_dir(:shop, \"priv/repo/migrations\"), :$1,
      prefix: \"tenant_a\", all: true)
  end)"
}
assemble() {
  fingerprint=$(mix goodbase.plugins.check | tail -1)
  [[ $fingerprint =~ ^[0-9a-f]{64}$ ]]
  mix release goodbase --overwrite
}
verify() { test "$(release_eval 'GoodBase.Release.check_plugins!()' | tail -1)" = "$fingerprint"; }
assemble
migrate
test "$(sql "SELECT count(*) FROM plugin_installations")" = 0
release_eval 'GoodBase.Release.sync_plugins!()'
test "$(sql "SELECT count(*) FROM plugin_installations")" = 2
verify
sql "INSERT INTO acme_loyalty.awards VALUES (gen_random_uuid(),'old','event','effect',9)"
cp -R "$root/packages/acme_loyalty/package/." vendor/acme_loyalty/
mix compile
mix goodbase.plugins.gen.migration acme.loyalty --app shop
mix goodbase.plugins.gen.migration acme.loyalty --app shop
expect_failure mix goodbase.plugins.gen.migration acme.settings --app shop
expect_failure mix goodbase.plugins.gen.migration acme.loyalty --app goodbase
assemble
migrate
migrate
release_eval 'GoodBase.Release.sync_plugins!()'
verify
first=$(basename apps/shop/priv/repo/migrations/*_v01.exs | cut -d_ -f1)
second=$(basename apps/shop/priv/repo/migrations/*_v02.exs | cut -d_ -f1)
assert_deploy_lock
down="$bin/../lib/acme_loyalty-1.1.0/priv/plugin/sql/versions/v01/v01_down.sql"
mv "$down" "$root/held"
expect_error v01_down.sql release_eval "GoodBase.Release.rollback(GoodBase.Repo,$first)"
mv "$root/held" "$down"
verify
sql "CREATE SCHEMA tenant_a"
sql "CREATE TABLE tenant_a.schema_migrations (LIKE public.schema_migrations INCLUDING ALL)"
sql "INSERT INTO tenant_a.schema_migrations(version) VALUES ($first),($second)"
expect_error 'do not support a tenant prefix' tenant_migration down
verify
release_eval "GoodBase.Release.rollback(GoodBase.Repo,$second)"
test "$(sql 'SELECT points FROM acme_loyalty.awards')" = 9
sql "COMMENT ON TABLE acme_loyalty.schema_version IS 'AcmeLoyalty version=9'"
expect_failure migrate
sql "COMMENT ON TABLE acme_loyalty.schema_version IS 'AcmeLoyalty version=1'"
assert_failed_upgrade_preserves_v01() {
  sql "ALTER TABLE acme_loyalty.awards ADD COLUMN note text"
  expect_failure migrate
  test "$(sql "SELECT count(*) FROM schema_migrations WHERE version=$second")" = 0
  test "$(sql "SELECT obj_description('acme_loyalty.schema_version'::regclass)")" = 'AcmeLoyalty version=1'
  sql "ALTER TABLE acme_loyalty.awards DROP COLUMN note"
}
assert_failed_upgrade_preserves_v01
release_eval "GoodBase.Release.rollback(GoodBase.Repo,$first)"
test "$(sql "SELECT count(*) FROM pg_namespace WHERE nspname='acme_loyalty'")" = 0
sql "TRUNCATE tenant_a.schema_migrations"
expect_error 'do not support a tenant prefix' tenant_migration up
test "$(sql "SELECT count(*) FROM pg_namespace WHERE nspname='acme_loyalty'")" = 0
mix ecto.migrate
verify
mix ecto.rollback --step 1
migrate
release_eval 'GoodBase.Release.sync_plugins!()'
verify
sql "DELETE FROM schema_migrations WHERE version=$first"
expect_failure migrate
sql "INSERT INTO schema_migrations(version) VALUES ($first)"
expect_failure release_eval 'Application.put_env(:goodbase, GoodBase.Release, exclude_repos: [GoodBase.Repo]); GoodBase.Release.migrate()'
for path in "$bin"/../lib/acme_loyalty-*/priv/plugin/sql/versions/v02/v02_down.sql "$bin"/../lib/shop-*/priv/repo/migrations; do
  mv "$path" "$root/held"
  expect_failure migrate
  mv "$root/held" "$path"
done
cat > config/user_app.exs <<'CONFIG'
import Config
config :shop, ecto_repos: [GoodBase.Repo]
config :goodbase, GoodBase.Plugins, retained_migrations: [
  %{id: "acme.loyalty",app: :acme_loyalty,owner: :shop,migration: AcmeLoyalty.Migration,prefix: "acme_loyalty",target: 2}
]
CONFIG
assemble
migrate
release_eval 'GoodBase.Release.sync_plugins!()'
verify
mv config/user_app.exs "$root/retired"
export GOODBASE_APPS=goodbase,goodbase_web
assemble
migrate
release_eval 'GoodBase.Release.sync_plugins!()'
verify
elixir "$lifecycle" "$bin"
