import Config

config :goodbase_issues, ecto_repos: [GoodBase.Repo]

if System.get_env("PACKAGE_SCENARIO") != "excluded" do
  config :goodbase_issues,
    local_enabled: true,
    browser_enabled: true,
    retention_days: 30,
    local_capacity: 128,
    cloud_enabled: true,
    async: true

  config :goodbase, :extra_plugins,
    issues: %{
      id: "goodbase.issues",
      app: :goodbase_issues,
      entry: GoodBase.Issues.Plugin,
      activation: :installation,
      grants: [],
      allowed_kinds:
        ~w(settings_source workload_source runtime admin_router admin_navigation pre_parser_plug root_head)a
    }

  config :goodbase, GoodBase.Plugins.Runtime, placements: %{{"goodbase.issues", "issues"} => :web}

  if "goodbase_runtime" in String.split(System.get_env("GOODBASE_APPS", ""), ",") do
    config :goodbase_issues,
           :trusted_failure_provider,
           GoodBase.Runtime.Production.Collector.Callback

    config :goodbase_runtime, :extra_runtime_incident_sinks, local: GoodBase.Issues.IncidentSink
  end
end
