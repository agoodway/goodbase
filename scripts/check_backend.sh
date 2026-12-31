#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../app"
export MIX_ENV=test GOODBASE_APPS=all
unset GOODBASE_EXCLUDE_APPS MIX_BUILD_PATH MIX_BUILD_ROOT MIX_TEST_PARTITION BRANCH_DB DATABASE_URL

case ${1:-} in
  lock-preflight)
    mix deps.get --check-locked
    mix deps.unlock --check-unused
    git diff --exit-code HEAD -- mix.lock
    exit 0
    ;;
  prepare)
    mix compile --warnings-as-errors
    mix do --app goodbase_web cmd mix assets.setup
    mix do --app goodbase_web cmd mix assets.build
    mix do --app goodbase_analytics cmd mix ua_inspector.download --force
    exit 0
    ;;
  snapshot)
    # Finalize one warm local build after asset generation. From this barrier
    # on even analysis uses a copy, so queued jobs own no disposable state.
    mix compile --warnings-as-errors
    elixir -r umbrella_apps.exs -e '
      alias GoodBase.UmbrellaApps
      apps = UmbrellaApps.active_apps(".")
      missing = UmbrellaApps.upstream_apps() -- apps
      if missing != [], do: raise("missing apps: #{inspect(missing)}")
      for app <- apps do
        if Path.wildcard("apps/#{app}/test/**/*_test.exs") == [],
          do: raise("no tests for #{app}")
      end
      if output = System.get_env("GOODFLOWS_OUTPUT") do
        otp = Path.join([to_string(:code.root_dir()), "releases", System.otp_release(), "OTP_VERSION"])
        versions = %{otp: String.trim(File.read!(otp)), elixir: System.version()}
        File.write!(output, JSON.encode!(versions))
      end'
    exit 0
    ;;
  analysis|core|web|optional) ;;
  *) echo "Unknown backend job: ${1:-}" >&2; exit 2 ;;
esac

cleanup() {
  trap '' HUP INT TERM
  rm -rf -- "$build"
  if [[ -n ${owned_db:-} ]]; then
    dropdb --force --if-exists "$owned_db"
  fi
}

# Keep the same depth for Mix's relative symlinks. Copy on job start so
# cancellation before a job starts cannot strand its copy or its database.
build=$(mktemp -d "$PWD/_build/backend-$1-XXXXXXXXXXXX")
owned_db=
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
cp -a _build/test/. "$build/"
export MIX_BUILD_PATH="$build"
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
  export ERL_FLAGS="${ERL_FLAGS:-} +S 2:2"
fi
if [[ $1 == analysis ]]; then
  mix check.static
  exit 0
fi

args=()
for file in apps/*/mix.exs; do
  app=${file%/mix.exs}
  case ${app#apps/} in
    goodbase) group=core ;;
    goodbase_web) group=web ;;
    *) group=optional ;;
  esac
  if [[ $group == "$1" ]]; then args+=(--app "${app#apps/}"); fi
done
if (( ${#args[@]} == 0 )); then echo "Empty test group: $1" >&2; exit 1; fi

seed=()
if [[ -n ${TEST_SEED:-} ]]; then
  [[ $TEST_SEED =~ ^[0-9]+$ ]] || { echo 'Expected numeric TEST_SEED' >&2; exit 2; }
  seed=(--seed "$TEST_SEED")
fi

# Match config/test.exs and config/runtime.exs. Never adopt an existing DB.
export PGHOST=localhost PGPORT=5432 PGUSER=postgres PGPASSWORD=postgres
export BRANCH_DB="gf_${build##*-}_$1"
db="goodbase_${BRANCH_DB}_test"
echo "$1: $db ${args[*]}"
createdb "$db"
owned_db=$db
mix ecto.migrate --quiet
mix do "${args[@]}" test --max-cases 2 "${seed[@]}" | tee "$build/results.log"
python3 -B ../scripts/goodflows/compare_summaries.py "$build/results.log" "${args[@]}"
