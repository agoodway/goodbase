import Config

if System.get_env("PACKAGE_SCENARIO") != "excluded" do
  config :goodbase_realtime, resources: []

  config :goodbase, :extra_plugins,
    realtime: %{
      id: "goodbase.realtime",
      app: :goodbase_realtime,
      entry: GoodBase.Realtime.Plugin,
      activation: :installation,
      grants: [],
      allowed_kinds: [:hook_source, :runtime, :channel]
    }

  config :goodbase, GoodBase.Plugins,
    registration_policies: %{
      {"goodbase.realtime", :channel, "changes", :resource} => %{
        authorize: GoodBase.Realtime.Plugin
      }
    }
end
