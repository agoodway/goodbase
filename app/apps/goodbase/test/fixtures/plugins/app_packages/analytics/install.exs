import Config

config :goodbase_analytics, ecto_repos: [GoodBase.Repo]

config :good_analytics,
  repo: GoodBase.Repo,
  api_key_secret: System.fetch_env!("SECRET_KEY_BASE"),
  auto_create_partitions: false

config :ua_inspector,
  remote_release: "6.5.2",
  database_path:
    Path.expand("../apps/goodbase/test/fixtures/plugins/app_packages/analytics/ua/6.5.2", __DIR__),
  downloader_adapter: GoodBase.Analytics.Offline,
  startup_sync: true

if System.fetch_env!("PACKAGE_SCENARIO") in ["fresh", "upgrade"] do
  config :goodbase, :extra_plugins,
    analytics: %{
      id: "goodbase.analytics",
      app: :goodbase_analytics,
      activation: :installation,
      entry: GoodBase.Analytics.Plugin,
      grants: [],
      allowed_kinds:
        ~w(workload_source pgflow_group runtime permission_feature browser_router navigation admin_router admin_navigation browser_plug pre_parser_plug account_on_mount root_head mcp_component)a
    }

  config :goodbase, GoodBase.Plugins.Runtime, provider_deadline_ms: 9000, host_shutdown_ms: 1500

  config :goodbase, GoodBase.Plugins,
    registration_policies: %{
      {"goodbase.analytics", :mcp_component, "analytics", "access"} => %{
        "get_analytics_report" => {:superadmin, :read},
        "get_analytics_timeseries" => {:superadmin, :read}
      }
    }
end
