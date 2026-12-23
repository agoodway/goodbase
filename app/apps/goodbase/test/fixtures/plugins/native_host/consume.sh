#!/usr/bin/env bash
set -euo pipefail
archive=$(realpath "$1")
app=$2
db=$3
root=$(realpath -m "$4")
[[ $app =~ ^[a-z][a-z0-9_]+$ && $db =~ ^[a-z][a-z0-9_]+$ ]]
[[ $root != "$(realpath ..)" && $root != "$(realpath ..)/"* ]]
tar -xOf "$archive" metadata.config | grep -Fx "{<<\"app\">>,<<\"$app\">>}."
test -f umbrella_apps.exs
mkdir -m 700 "$root"
mkdir "$root/app"
rsync -a --exclude /_build --exclude /priv/plts --exclude '/.env*' \
  --exclude '/config/user_app*.exs' --exclude /user_apps.exs --exclude /vendor \
  --exclude "/apps/$app" --exclude "/apps/goodbase/test/fixtures/plugins/$app" \
  --exclude /apps/goodbase_web/priv/static/assets --exclude /apps/goodbase_web/priv/static/cache_manifest.json \
  ./ "$root/app/"
mkdir "$root/app/_build"
for tool in _build/esbuild-* _build/tailwind-*; do
  if [[ -x $tool ]]; then cp "$tool" "$root/app/_build/"; fi
done
cd "$root/app"
mkdir -p "vendor/$app"
tar -xOf "$archive" contents.tar.gz | tar -xz -C "vendor/$app"
test -f "vendor/$app/mix.exs"
cat > "$root/env" <<ENV
unset MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH PHX_SERVER BRANCH_DB MIX_TEST_PARTITION
export DATABASE_URL=postgres://postgres:postgres@localhost:${PGPORT:-5432}/$db
export GOODBASE_APPS=goodbase,goodbase_web,consumer
export MIX_ENV=prod MAILER_ADAPTER=disabled
export SECRET_KEY_BASE=$(openssl rand -hex 64)
export GOODBASE_VAULT_KEY=$(openssl rand -base64 32)
ENV
mkdir apps/consumer
cat > apps/consumer/mix.exs <<MIX
defmodule Consumer.MixProject do
  use Mix.Project
  def project do
    [
      app: :consumer,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      deps: [
        {:goodbase, in_umbrella: true},
        {:goodbase_web, in_umbrella: true},
        {:$app, path: "../../vendor/$app"}
      ]
    ]
  end
end
MIX
cat > config/user_app.runtime.exs <<'CONFIG'
import Config
if config_env() == :test do
  config :goodbase, GoodBase.Repo, url: System.fetch_env!("DATABASE_URL")
end
CONFIG
