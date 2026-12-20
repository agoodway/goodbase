import Config

config :goodbase_cdc, ecto_repos: [GoodBase.Repo]
config :goodbase_cdc, GoodBase.CDC, enabled: false

if System.get_env("PACKAGE_SCENARIO") != "excluded" do
  config :goodbase, :extra_plugins,
    cdc: %{
      id: "goodbase.cdc",
      app: :goodbase_cdc,
      entry: GoodBase.CDC.Plugin,
      adapter: GoodBase.Plugins.NoServices,
      activation: :installation,
      grants: [],
      allowed_kinds: [:workload_source, :runtime]
    }
end

# Synthetic host budget for this disposable consumer.
config :goodbase, GoodBase.Plugins.Runtime, provider_deadline_ms: 30_000, host_shutdown_ms: 10_000
