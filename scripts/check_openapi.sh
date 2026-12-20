#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../app"
unset GOODBASE_EXCLUDE_APPS
export GOODBASE_APPS=goodbase,goodbase_web,goodbase_issues,goodbase_runtime,goodbase_support,goodbase_analytics,goodbase_webhooks,goodbase_realtime,goodbase_search
export MIX_ENV=dev PORT=4000 PHX_HOST=localhost PHX_SERVER=false

# The regular export task starts the database-backed umbrella. Only the
# endpoint is needed to resolve the server URL for the same upstream spec.
mix run --no-start -e '
  {:ok, _} = Application.ensure_all_started(:phoenix)
  {:ok, _} = GoodBaseWeb.Endpoint.start_link()

  upstream =
    GoodBaseWeb.ApiSpec.spec(:upstream)
    |> OpenApiSpex.OpenApi.to_map(vendor_extensions: false)
    |> Jason.encode!()
    |> Jason.decode!()

  for {client, path} <- [
        web: "packages/api-client/openapi.json",
        ios: "sdks/swift/Sources/GoodBaseAPI/openapi.json",
        cli: "crates/goodbase-client/openapi.json"
      ] do
    unless Jason.decode!(File.read!("../" <> path)) == upstream do
      Mix.raise("#{path} differs from Phoenix. Run just #{client} spec.")
    end
  end
'
