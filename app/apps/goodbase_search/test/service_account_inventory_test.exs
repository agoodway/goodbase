defmodule GoodBase.Search.ServiceAccountInventoryTest do
  @moduledoc """
  Pins which search API actions and tools service accounts may use. A rule that names a
  permission accepts them by default, so a new one must say
  `service_account: false` or be added to the list here on purpose.
  """
  use ExUnit.Case, async: true

  alias GoodBase.Authorization.Rule
  alias GoodBaseWeb.ApiAccess

  setup_all do
    modules = Application.spec(:goodbase_search, :modules)
    Enum.each(modules, &Code.ensure_loaded!/1)

    routes =
      for module <- modules,
          {action, %Rule{} = rule} <- ApiAccess.rules(module) || [],
          do: {{module |> Module.split() |> List.last(), action}, rule}

    tools =
      for module <- modules,
          function_exported?(module, :__mcp_access__, 0),
          {tool, scope, permission, superadmin} <- module.__mcp_access__(),
          opts = Map.get(module.__mcp_access_options__(), tool, []),
          do: {tool, Rule.new("mcp", scope, permission, [superadmin: superadmin] ++ opts)}

    %{routes: routes, tools: tools}
  end

  defp accepting(rules),
    do: for({name, rule} <- rules, Rule.accepts_service_account?(rule), do: name) |> Enum.sort()

  test "no API action accepts a service account", %{routes: routes} do
    assert length(routes) == 6
    assert accepting(routes) == []
  end

  test "no tool accepts a service account", %{tools: tools} do
    assert length(tools) == 6
    assert accepting(tools) == []
  end
end
