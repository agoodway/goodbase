import Config

config :goodbase_runtime, ecto_repos: [GoodBase.Repo]

if System.get_env("PACKAGE_SCENARIO") != "excluded" do
  config :goodbase_runtime,
    environment: config_env(),
    local_enabled: false,
    history_enabled: false

  if config_env() == :dev do
    config :goodbase_runtime, GoodBase.Runtime.Diagnostics,
      trusted_apps: [:goodbase, :goodbase_web]
  end

  peers =
    String.split(
      System.get_env("GOODBASE_APPS", "") <> "," <> System.get_env("GB_PACKAGE_HOST", ""),
      ","
    )

  if "goodbase_issues" in peers do
    config :goodbase_issues,
           :trusted_failure_provider,
           GoodBase.Runtime.Production.Collector.Callback

    config :goodbase_runtime, :extra_runtime_incident_sinks, local: GoodBase.Issues.IncidentSink
  end

  config :goodbase_web, :pre_parser_plugs, runtime: {GoodBase.RuntimeWeb.Ingress, []}

  config :goodbase, GoodBase.Plugins.Runtime,
    placements: %{{"goodbase.runtime", "runtime"} => :web}

  config :goodbase, :extra_plugins,
    runtime: %{
      id: "goodbase.runtime",
      app: :goodbase_runtime,
      entry: GoodBase.Runtime.Plugin,
      activation: :installation,
      grants: [],
      allowed_kinds: ~w(runtime permission_feature api_router root_head)a
    }
end

if config_env() == :test do
  config :goodbase, GoodBase.Plugins.Runtime,
    provider_deadline_ms: 30_000,
    host_shutdown_ms: 10_000
end
