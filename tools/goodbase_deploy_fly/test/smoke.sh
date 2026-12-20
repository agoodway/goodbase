#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# != 3 || ! $1 =~ ^gb-smoke-[a-z0-9-]+$ || ${AUTHORIZED_FLY_SMOKE_APP:-} != "$1" ]]; then
  echo "Expected authorized gb-smoke-APP, app directory and persistent coordinator directory" >&2
  exit 2
fi
: "${GOODBASE_DEPLOY_SIGNING_KEY:?set the disposable development signing seed}"
: "${FLY_API_TOKEN:?set a disposable app token}"
export FLY_NO_UPDATE_CHECK=1 FLY_NO_UPDATE=1 FLY_DISABLE_TELEMETRY=1 HEX_OFFLINE=1
export SMOKE_APP="$1" SMOKE_DIR="$2" SMOKE_STORE="$3"
export SMOKE_REVISION="$(git -C "$2" rev-parse HEAD)"
mix run -e '
  alias GoodBase.Deploy.{Runner, Fly.Adapter}
  <<seed::binary-size(32)>> = Base.decode64!(System.fetch_env!("GOODBASE_DEPLOY_SIGNING_KEY"))
  System.delete_env("GOODBASE_DEPLOY_SIGNING_KEY")
  dir = Path.expand(System.fetch_env!("SMOKE_DIR"))
  app = System.fetch_env!("SMOKE_APP")
  {json, 0} = System.cmd("fly", ["config", "show", "--local", "--config", Path.join(dir,"fly.toml")])
  %{"app" => ^app, "primary_region" => region} = JSON.decode!(json)
  t = %{provider: :fly, app: app, dir: dir, environment: "development",
        signer: fn msg -> :crypto.sign(:eddsa, :none, msg, [seed, :ed25519]) end,
        revision: System.fetch_env!("SMOKE_REVISION"), groups: %{"app" => {:web,[region]}},
        coordinator: {:local, Path.expand(System.fetch_env!("SMOKE_STORE"))}}
  {:ok, release} = Runner.deploy(Adapter,t)
  {:ok, ^release} = Runner.resume(Adapter,t,release.deployment_id)
  IO.puts("Verified #{release.deployment_id} #{release.digest}")
'
