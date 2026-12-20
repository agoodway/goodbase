defmodule GoodBase.MCP.Catalog do
  @moduledoc """
  Selects the complete MCP catalog a caller may discover before pagination.
  Listing a tool and reading its view require independent access rules.
  """

  alias Arbor.MCP.Apps
  alias Arbor.MCP.Server.ResultNormalizer
  alias GoodBase.AccountProfiles.MCPOperations
  alias GoodBase.MCP.{Context, PluginTool, Policy}

  @ui_keys ["ui", "ui/resourceUri", :ui, :"ui/resourceUri"]

  @typep selection :: {:ok, %{tools: [map()], resources: [map()]}} | {:error, term()}

  @doc "Returns sorted Arbor definitions for one audience and protocol era."
  @spec select([map()], [map()], Policy.rules(), Context.t(), map()) :: selection()
  @spec select([map()], [map()], Policy.rules(), Context.t(), map(), :modern | :legacy) ::
          selection()
  def select(tools, resources, rules, context, capabilities, era \\ :legacy) do
    apps? = Apps.supported?(capabilities)
    plugins = PluginTool.visible(rules, context.scope)
    hidden = MCPOperations.disabled(rules, context.scope)

    readable =
      for resource <- resources,
          apps? or not Policy.ui_resource?(resource.uri),
          key = Policy.resource_key(rules, resource.uri),
          Policy.callable?(rules, key, context, plugins, hidden),
          do: resource

    callable =
      for tool <- tools,
          Policy.callable?(rules, tool.name, context, plugins, hidden),
          into: %{} do
        {tool.name, tool}
      end

    with {:ok, selected} <- Apps.tools_for_client(Enum.map(callable, &apps_tool/1), capabilities) do
      uris = MapSet.new(readable, & &1.uri)

      visible =
        Enum.flat_map(selected, fn tool ->
          select_tool(callable[tool["name"]], tool, uris)
        end)

      {:ok, %{tools: prepare_tools(visible, era), resources: Enum.sort_by(readable, & &1.uri)}}
    end
  end

  defp prepare_tools(tools, :legacy), do: Enum.sort_by(tools, & &1.name)

  defp prepare_tools(tools, :modern) do
    # Arbor prepares wire copies. Keep its eligibility and order, but return DSL definitions.
    definitions = Map.new(tools, &{&1.name, &1})

    for tool <- ResultNormalizer.prepare_tools_list(tools),
        do: Map.fetch!(definitions, tool["name"])
  end

  # Give Apps a string-keyed copy of just the fields it selects.
  defp apps_tool({name, %{_meta: meta}}) when is_map(meta) do
    ui = meta |> Map.take(@ui_keys) |> Jason.encode!() |> Jason.decode!()
    %{"name" => name, "_meta" => ui}
  end

  defp apps_tool({name, %{_meta: meta}}), do: %{"name" => name, "_meta" => meta}
  defp apps_tool({name, _tool}), do: %{"name" => name}

  defp select_tool(definition, tool, uris) do
    other = definition |> Map.get(:_meta, %{}) |> Map.drop(@ui_keys)
    meta = Map.merge(other, Map.get(tool, "_meta", %{}))
    ui = Map.get(meta, "ui", %{})
    uri = ui["resourceUri"] || meta["ui/resourceUri"]

    cond do
      is_nil(uri) or MapSet.member?(uris, uri) ->
        [put_nonempty(definition, :_meta, meta)]

      Apps.visible_to?(tool, :model) ->
        fallback =
          meta
          |> Map.delete("ui/resourceUri")
          |> put_nonempty("ui", Map.delete(ui, "resourceUri"))

        [put_nonempty(definition, :_meta, fallback)]

      true ->
        []
    end
  end

  defp put_nonempty(map, key, value) when map_size(value) == 0, do: Map.delete(map, key)
  defp put_nonempty(map, key, value), do: Map.put(map, key, value)
end
