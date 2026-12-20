alias GoodBase.{MCP, Plugins}
alias GoodBase.Plugins.Registration
path = Path.join(__DIR__, "host.exs")

for env <- [:dev, :test, :prod] do
  config = Config.Reader.read!(path, env: env)
  policies = config[:goodbase][Plugins][:registration_policies]

  modules = %{
    "search" => GoodBase.Search.Tools,
    "issues" => GoodBase.Issues.MCP.AdminTools,
    "support" => GoodBase.Support.MCP.AdminTools,
    "analytics" => GoodBase.Analytics.MCP.AdminTools
  }

  true = map_size(policies) == map_size(modules)
  24 = Enum.sum(for {_, actions} <- policies, do: map_size(actions))

  for {{owner, kind, key, policy}, actions} <- policies do
    true = owner == "goodbase." <> key and kind == :mcp_component and policy == "access"
    mod = Map.fetch!(modules, key)
    Code.ensure_loaded!(mod)

    row = %Registration{
      plugin_id: owner,
      kind: kind,
      key: key,
      capability: "tools",
      options: %{module: mod, policy: policy},
      policy_actions: actions
    }

    :ok = MCP.validate_component!(row)
    IO.puts("#{env} #{key} #{MCP.audience(row)} #{map_size(actions)} grants")
  end
end
