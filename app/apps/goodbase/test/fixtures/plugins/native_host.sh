#!/usr/bin/env bash
set -euo pipefail
f=apps/goodbase/test/fixtures/plugins
test -f "$f/host.sh"
migration_check=$(realpath "$f/native_host/migrations.exs")
unset MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_ENV PHX_SERVER
root=$(mktemp -d "${TMPDIR:-/tmp}/goodbase-native.XXXXXXXX")
db="native_host_${BASHPID}_$(openssl rand -hex 5)"
export PGHOST=localhost PGUSER=postgres PGPASSWORD=postgres PGPORT=${PGPORT:-5432}
server=
created=
scenario_db=
stop_server() {
  if [[ -n ${server:-} ]]; then
    kill "$server" 2>/dev/null || true
    wait "$server" || true
    server=
  fi
}
cleanup() {
  stop_server
  if [[ -n ${scenario_db:-} ]]; then dropdb "$scenario_db"; fi
  if [[ -n ${created:-} ]]; then dropdb "$db"; fi
  rm -rf "$root"
}
trap cleanup EXIT
trap "exit 1" INT TERM
cp -R "$f/acme_native" "$root/local"
cp "$f/native_host/no_chain.ex.in" "$root/local/lib/no_chain.ex"
(cd "$root/local" && mix hex.build -o "$root/native.tar")
bash "$f/native_host/consume.sh" "$root/native.tar" acme_native "$db" "$root/host"
bash "$f/package.sh" "$root/host/packages"
cd "$root/host/app"
source ../env
export GOODBASE_APPS="$GOODBASE_APPS,shop"
export GOODBASE_PROVIDER_DEADLINE_MS=30000 GOODBASE_HOST_SHUTDOWN_MS=1500
createdb "$db"
created=1
psql -X -v ON_ERROR_STOP=1 -d postgres -c "ALTER DATABASE \"$db\" SET timezone='Etc/UTC'"
cat "$f/native_host/user_app.runtime.exs.in" >> config/user_app.runtime.exs
touch ../.plugin-rehearsal
mv vendor ../archive
GOODBASE_APPS=goodbase,goodbase_web,shop bash "$f/host.sh" "$root/host/packages"
mv "$root/local" vendor/acme_native
cp config/user_app.exs ../legacy
cat "$f/native_host/admit.exs.in" >> config/user_app.exs
snapshot() {
  mix run --no-start -e '
    rows = GoodBase.Plugins.candidate().by_id["acme.native"].registrations
    File.write!(hd(System.argv()), :erlang.term_to_binary(rows, [:deterministic]))
  ' "$1"
}
snapshot ../local.etf
rm -rf vendor/acme_native _build/prod/lib/acme_native
mv ../archive/acme_native vendor/
snapshot ../archive.etf
cmp ../local.etf ../archive.etf
cp config/user_app.runtime.exs ../runtime.exs
echo 'config :goodbase_web, :dashboard_nav, account: [items: [native: [label: "Host item"]]]' >> config/user_app.runtime.exs
expect_conflict() {
  if mix "$@" > ../conflict.log 2>&1; then
    echo "Expected runtime navigation conflict from $1" >&2
    exit 1
  fi
  grep -F 'conflicting {:navigation, "native"}' ../conflict.log || { cat ../conflict.log; exit 1; }
}
expect_conflict goodbase.plugins.check
expect_conflict goodbase.plugins.gen.migration acme.native --app shop
test -z "$(find apps/shop/priv/repo/migrations -name '*_acme_native_*.exs')"
mv ../runtime.exs config/user_app.runtime.exs
mix goodbase.plugins.gen.migration acme.native --app shop
mix goodbase.plugins.gen.migration acme.native --app shop
test "$(find apps/shop/priv/repo/migrations -name '*_acme_native_*.exs' | wc -l)" = 1
mix do --app goodbase_web assets.setup
web=apps/goodbase_web
cp "$f/native_host/smoke.sh" "$root/"
for phase in installed retired; do
  if [[ $phase == retired ]]; then
    cat ../legacy "$f/native_host/retire.exs.in" > config/user_app.exs
    rm -rf vendor/acme_native/assets _build/prod/lib/acme_native
    find vendor/acme_native/lib -name '*.ex' ! -name migration.ex -delete
    rm -rf "$web/priv/static/assets" "$web/priv/static/cache_manifest.json"
  fi
  fingerprint=$(mix goodbase.plugins.check | tail -1)
  [[ $fingerprint =~ ^[0-9a-f]{64}$ ]]
  mix do --app goodbase_web assets.deploy
  if [[ $phase == installed ]]; then
    grep -q NativeItems "$web/priv/static/assets/js/app.js"
    grep -q '\.native-items' "$web/priv/static/assets/css/app.css"
  elif grep -rEql 'NativeItems|\.native-items' "$web/assets/generated" "$web/priv/static/assets"; then
    echo 'Stale native assets' >&2
    exit 1
  fi
  mix release goodbase
  mv _build/prod/rel/goodbase "$root/$phase"
  bin="$root/$phase/bin"
  cd "$root"
  if [[ $phase == installed ]]; then
    mv host/app held
  else
    rm -rf host
  fi
  "$bin/migrate"
  if [[ $phase == installed ]]; then
    for mode in chains no_chains; do
      for scenario in replay parked; do
        if [[ $mode == chains ]]; then
          createdb -T "$db" "${db}_scenario"
        else
          createdb "${db}_scenario"
        fi
        scenario_db="${db}_scenario"
        DATABASE_URL="${DATABASE_URL%/*}/$scenario_db" \
          "$bin/goodbase" eval 'Code.require_file(hd(System.argv()))' "$migration_check" "$mode" "$scenario"
        dropdb "$scenario_db"
        scenario_db=
      done
    done
  fi
  "$bin/goodbase" eval 'GoodBase.Release.sync_plugins!()'
  test "$("$bin/goodbase" eval 'GoodBase.Release.check_plugins!()' | tail -1)" = "$fingerprint"
  source ./smoke.sh
  stop_server
  if [[ $phase == installed ]]; then
    mv held host/app
    cd host/app
    MIX_ENV=test mix run "$f/native_host/check.exs"
  fi
done
