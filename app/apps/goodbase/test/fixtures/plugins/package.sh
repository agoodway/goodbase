#!/usr/bin/env bash
set -euo pipefail
out=${1:?provide an absolute temporary output directory}
[[ $out == /* ]]
out=$(realpath -m "$out")
checkout=$(realpath ..)
[[ $out != "$checkout" && $out != "$checkout/"* ]]
mkdir "$out"
fixtures=$(dirname "$0")
for name in acme_settings acme_loyalty v01; do
  src=$name
  if [[ $name == v01 ]]; then src=acme_loyalty; fi
  mkdir -p "$out/$name"
  cp -R "$fixtures/$src" "$out/$name/src"
  cp mix.lock "$out/$name/src/"
  (
    cd "$out/$name/src"
    if [[ $name == v01 ]]; then
      sed -i 's/1\.1\.0/1.0.0/g;s/"target" => 2/"target" => 1/' mix.exs lib/plugin.ex
      sed -i '/^defmodule AcmeLoyalty.Migrations.V02/,/^end/d;s/, AcmeLoyalty.Migrations.V02//' lib/migration.ex
      rm -r priv/plugin/sql/versions/v02
    fi
    mv test/plugin_test.exs.in test/plugin_test.exs
    echo 'ExUnit.start()' > test/test_helper.exs
    export MIX_ENV=test
    mix deps.get
    mix compile --warnings-as-errors
    mix test
    mix hex.build
    mkdir ../package
    tar -xOf "$src"-*.tar metadata.config | grep "$src"
    tar -xOf "$src"-*.tar contents.tar.gz | tar -xz -C ../package
  )
done
