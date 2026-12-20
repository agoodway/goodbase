#!/usr/bin/env bash
set -euo pipefail
x=$(realpath "$(dirname "$0")")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
unset MIX_BUILD_PATH MIX_TEST_PARTITION MIX_ENV
export HEX_OFFLINE=1
(cd "$x/synthetic"; mix hex.build -o "$work/proof.tar")
bash "$x/../native_host/consume.sh" "$work/proof.tar" compat_proof gb_unused "$work/host"
cd "$work/host/app"
source ../env
export MIX_ENV=test GOODBASE_WORKLOADS=none
cp "$x/synthetic/host.exs" config/user_app.exs
if [[ -n ${GB_DEP_SEED:-} ]]; then
  mkdir -p _build/test/lib
  for dir in "$GB_DEP_SEED"/*; do
    name=$(basename "$dir")
    [[ $name != goodbase* && -d deps/$name ]] || continue
    cp -a "$dir" _build/test/lib/
  done
fi
for GOODBASE_APPS in goodbase,goodbase_web,consumer all; do
  mix compile --warnings-as-errors
  mix run --no-start "$x/synthetic/check.exs" present
done
cp "$OLDPWD/mix.exs" mix.exs
rm -rf apps/consumer vendor/compat_proof config/user_app.exs _build/test/lib/{compat_proof,goodbase*,consumer}
export GOODBASE_APPS=goodbase,goodbase_web
mix compile --warnings-as-errors
mix run --no-start "$x/synthetic/check.exs" absent
