#!/usr/bin/env bash
set -euo pipefail
f=apps/goodbase/test/fixtures/plugins
test -f ../.plugin-rehearsal
test "$(pwd -P)" = "$(realpath "$1/../app")"
test ! -e apps/shop
mkdir vendor
cp -R "$1/v01/package" vendor/acme_loyalty
cp -R "$1/acme_settings/package" vendor/acme_settings
cp -R "$f/shop" apps/shop
cp "$f/user_app.exs.in" config/user_app.exs
if [[ ${MIX_ENV:-dev} != test ]]; then
  mkdir -p apps/shop/support
  cp apps/goodbase/test/support/hooks/fixtures.ex apps/shop/support/
fi
mix compile
mix goodbase.plugins.gen.migration acme.loyalty --app shop
mix goodbase.plugins.check
