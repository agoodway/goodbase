#!/usr/bin/env bash
set -euo pipefail
umask 077
out=
baseline=
registry="$(dirname "$0")/workloads.json"
workload=account.zone.save
policy=
patch_file=
applied=0
mode=capture
usage() {
  echo "usage: browser.sh [list | regression NEW_DIR | replay --patch FILE [--applied] [--workload ID] [--policy FILE] NEW_DIR | trace [--workload ID] NEW_DIR | capture [--workload ID] [--policy FILE] NEW_DIR [BASELINE_RUN]]" >&2
  exit 2
}
if (( $# )); then
  if [[ $1 == list && $# == 1 ]]; then cat "$registry"; exit 0; fi
  if [[ $1 == regression ]]; then
    [[ $# == 2 && $2 != --* ]] || usage
    workload=notifications.batch
    patch_file=$(realpath -e -- "$(dirname "$0")/batch.patch")
    policy=$(realpath -e -- "$(dirname "$0")/batch.policy.json")
    applied=1
  else
    [[ $1 == capture || $1 == replay || $1 == trace ]] || usage
  fi
  mode=$1
  shift
  while [[ ${1:-} == --* ]]; do
    if [[ $1 == --applied && $mode == replay ]]; then applied=1; shift; continue; fi
    (( $# >= 2 )) || usage
    case $1 in
      --workload) workload=$2 ;;
      --patch) [[ $mode == replay && -z $patch_file ]] || usage; patch_file=$2 ;;
      --policy) policy=$2 ;;
      *) usage ;;
    esac
    shift 2
  done
  (( $# == 1 || $# == 2 )) || usage
  jq -e --arg id "$workload" '[.[] | select(.id == $id)] | length == 1' "$registry" >/dev/null || usage
  if [[ $mode == replay || $mode == regression ]]; then
    [[ $# == 1 && -f $patch_file ]] || usage
    patch_file=$(realpath -e -- "$patch_file")
  elif (( $# == 2 )); then
    [[ $mode == capture ]] || usage
    baseline=$(realpath -e -- "$2")
    [[ -f $baseline ]] || usage
  elif [[ -n $policy ]]; then
    usage
  fi
  if [[ -n $baseline || -n $patch_file ]]; then
    policy=$(realpath -e -- "${policy:-$(dirname "$0")/save-compare.policy.json}")
    [[ -f $policy ]] || usage
  fi
  mkdir -- "$1"
  out=$(realpath -- "$1")
fi
cd "$(dirname "$0")/../../../.."
cli="$PWD/../clients/cli"
cargo build --offline --locked --jobs 4 --manifest-path "$cli/Cargo.toml" --target-dir "$cli/target"
playwright_modules="$(dirname "$(command -v playwright)")/.."
NODE_PATH="$playwright_modules" node -e 'require("playwright")'

tmp=$(mktemp -d /tmp/gb-browser.XXXXXXXX)
tree=$(printf '%s/app' "$tmp" | sha256sum)
cleanup() {
  if [[ -f "$tmp/db/postmaster.pid" ]]; then
    pg_ctl -D "$tmp/db" -m immediate -w stop
  fi
  rmdir "/tmp/gbr-$UID/${tree:0:24}" 2>/dev/null || true
  rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

mkdir -p "$tmp/app/_build" "$tmp/home"
# Pin the executable even if another Cargo invocation changes features mid-run.
cp "$cli/target/debug/goodbase" "$tmp/goodbase"
cp -a --reflink=auto apps config deps mix.exs mix.lock umbrella_apps.exs uuid_compat.exs "$tmp/app/"
cp -a --reflink=auto _build/{esbuild-linux-x64,tailwind-linux-x64-*} "$tmp/app/_build/"
if [[ -d _build/test/lib ]]; then
  mkdir -p "$tmp/app/_build/test"
  cp -a --reflink=auto _build/test/lib "$tmp/app/_build/test/"
fi
cd "$tmp/app"
initdb -D "$tmp/db" -U postgres --auth-local=trust --auth-host=reject --no-sync >/dev/null
pg_ctl -D "$tmp/db" -l "$tmp/pg.log" -o "-h '' -k $tmp -p 5432" -w start

local_env=(env -i LANG=C.UTF-8 PATH="$PATH" HOME="$tmp/home" TMPDIR="$tmp" MIX_HOME="${MIX_HOME:-$HOME/.mix}" \
  HEX_HOME="${HEX_HOME:-$HOME/.hex}" HEX_OFFLINE=1 MIX_ENV=test MIX_TEST_PARTITION="${MIX_TEST_PARTITION:-$$}" \
  ERL_FLAGS="+S 4:4" RAYON_NUM_THREADS=4 NODE_PATH="$playwright_modules" \
  GB_MODE="$mode" GB_WORKLOAD="$workload" GB_CAPTURE="$out" GB_DELAY="${GB_DELAY:-0}" \
  GOODBASE_RUNTIME_CLI="$tmp/goodbase" PGHOST="$tmp")
acceptance=apps/goodbase_runtime/test/acceptance
if [[ $mode == regression || $mode == replay ]]; then
  source "$acceptance/replay.sh"
  run_replay
  exit
fi
"${local_env[@]}" mix run --no-start "$acceptance/browser_helper.exs" || exit 4

if [[ -z $out ]]; then
  "${local_env[@]}" mix run --no-start "$acceptance/rebuild_helper.exs"
elif [[ $mode == capture && -z $baseline && ${GB_DELAY:-0} == 0 ]]; then
  node "$acceptance/replay.cjs" "$out" "$workload" capture | tee "$out/result.json"
elif [[ -n $baseline ]]; then
  "${local_env[@]}" "$tmp/goodbase" runtime verify compare \
    --baseline "$baseline" --candidate "$out/run.json" \
    --policy "$policy" --json | tee "$out/compare.json"
fi
