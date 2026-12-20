import Config

config :goodbase_search, ecto_repos: [GoodBase.Repo]

if System.fetch_env!("PACKAGE_SCENARIO") in ["fresh", "upgrade"] do
  config :goodbase, GoodBase.Repo, types: GoodBase.Search.VectorTypes

  config :goodbase, :extra_plugins,
    search: %{
      id: "goodbase.search",
      app: :goodbase_search,
      entry: GoodBase.Search.Plugin,
      activation: :installation,
      grants: [],
      allowed_kinds:
        ~w(workload_source runtime pgflow_group permission_feature hook_provider command_palette_provider admin_router admin_navigation api_router mcp_component)a
    }

  config :goodbase, GoodBase.Plugins.Runtime,
    placements: %{{"goodbase.search", "search"} => :web},
    provider_deadline_ms: 9000,
    host_shutdown_ms: 1500

  config :goodbase_search, mcp_enabled: true

  config :goodbase, GoodBase.Plugins,
    registration_policies: %{
      {"goodbase.search", :api_router, "search", :search} =>
        Map.new(~w(resources search suggest resolve retrieve similar)a, fn action ->
          {{GoodBase.SearchWeb.Api.SearchController, action}, {"api:read", :membership}}
        end),
      {"goodbase.search", :mcp_component, "search", "access"} =>
        Map.new(
          ~w(list_sources search retrieve find_similar get_document get_passage),
          &{&1, {:member, :read}}
        )
    }
end
