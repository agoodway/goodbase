defmodule GoodBase.MCP.CompositeServer do
  @moduledoc """
  An `Arbor.MCP.Server.Handler` that composes a `GoodBase.MCP.Server` with
  extra `GoodBase.MCP.Tools` components registered through config
  (`:extra_mcp_components` or `GoodBase.MCP` `components:`).

  `GoodBase.MCP.Supervisor` starts the runtime with this handler only when
  extra components are configured; otherwise it runs the server module
  directly.
  """

  use Arbor.MCP.Server.Handler

  alias Arbor.MCP.Error
  alias Arbor.MCP.Server.DSL.Builder
  alias GoodBase.MCP
  alias GoodBase.MCP.{Context, Policy}

  @doc "Delegates server info to the configured `GoodBase.MCP.server/0`."
  @spec __server_info__() :: map() | nil
  def __server_info__ do
    server = MCP.server()
    if function_exported?(server, :__server_info__, 0), do: server.__server_info__()
  end

  @doc "Delegates server instructions to the configured `GoodBase.MCP.server/0`."
  @spec __server_instructions__() :: String.t() | nil
  def __server_instructions__ do
    server = MCP.server()

    if function_exported?(server, :__server_instructions__, 0),
      do: server.__server_instructions__()
  end

  @doc "Merges server capabilities with tools and views from extra components."
  @spec __server_capabilities__() :: map()
  def __server_capabilities__ do
    server = MCP.server()

    base =
      if function_exported?(server, :__server_capabilities__, 0),
        do: server.__server_capabilities__(),
        else: %{}

    extras = MCP.components() -- server.__goodbase_mcp_components__()
    merge_capabilities(base, extras)
  end

  @impl GenServer
  def init({server, extra_components}) do
    with {:ok, inner} <- server.init([]) do
      server_info = server.__mcp_dsl_component__()
      extra_infos = Enum.map(extra_components, &{&1, &1.__mcp_dsl_component__()})

      server_tools = Enum.map(server_info.tools, &{&1.definition, server})

      extra_tools =
        for {mod, info} <- extra_infos, entry <- info.tools, do: {entry.definition, mod}

      all_tools = server_tools ++ extra_tools

      server_resources = Enum.map(server_info.resources, &{&1.definition, server})

      extra_resources =
        for {mod, info} <- extra_infos, entry <- info.resources, do: {entry.definition, mod}

      all_resources = server_resources ++ extra_resources

      {:ok,
       %{
         server: server,
         extra_components: extra_components,
         inner: inner,
         tools: Enum.map(all_tools, &elem(&1, 0)),
         tools_by_name: Map.new(all_tools, fn {def_, _mod} -> {def_.name, def_} end),
         tool_handlers: Map.new(all_tools, fn {def_, mod} -> {def_.name, mod} end),
         resources: Enum.map(all_resources, &elem(&1, 0)),
         resource_handlers: Map.new(all_resources, fn {def_, mod} -> {def_.uri, mod} end)
       }}
    end
  end

  @impl Arbor.MCP.Server.Handler
  def handle_initialize(params, state) do
    case state.server.handle_initialize(params, state.inner) do
      {:ok, result, new_inner} ->
        capabilities =
          result
          |> Map.get("capabilities", %{})
          |> merge_capabilities(state.extra_components)

        {:ok, Map.put(result, "capabilities", capabilities), %{state | inner: new_inner}}

      {:error, reason, new_inner} ->
        {:error, reason, %{state | inner: new_inner}}
    end
  end

  @impl Arbor.MCP.Server.Handler
  def handle_list_tools(cursor, state) do
    rules = Policy.rules(:account)
    context = Context.current()
    visible = Enum.filter(state.tools, &Policy.callable?(rules, &1.name, context))
    Builder.list_page(visible, cursor, nil, state)
  end

  @impl Arbor.MCP.Server.Handler
  def handle_get_tool(name, state) do
    {:ok, Map.get(state.tools_by_name, name), state}
  end

  @impl Arbor.MCP.Server.Handler
  def handle_call_tool(name, arguments, state) do
    case Map.get(state.tool_handlers, name) do
      nil ->
        {:error, Error.protocol_error(-32_602, "Unknown tool: #{name}"), state}

      module ->
        module.handle_call_tool(name, arguments, state.inner) |> rewrap(state)
    end
  end

  @impl Arbor.MCP.Server.Handler
  def handle_list_resources(cursor, state) do
    Builder.list_page(state.resources, cursor, nil, state)
  end

  @impl Arbor.MCP.Server.Handler
  def handle_read_resource(uri, state) do
    case Map.get(state.resource_handlers, uri) do
      nil ->
        {:error, Error.protocol_error(-32_002, "Resource not found: #{uri}"), state}

      module ->
        module.handle_read_resource(uri, state.inner) |> rewrap(state)
    end
  end

  defp rewrap({:ok, value, new_inner}, state), do: {:ok, value, %{state | inner: new_inner}}

  defp rewrap({:error, reason, new_inner}, state),
    do: {:error, reason, %{state | inner: new_inner}}

  defp merge_capabilities(base, extras) do
    infos = Enum.map(extras, & &1.__mcp_dsl_component__())
    has_tools? = Enum.any?(infos, &(&1.tools != []))
    has_resources? = Enum.any?(infos, &(&1.resources != []))

    base
    |> maybe_put_capability("tools", has_tools?)
    |> maybe_put_capability("resources", has_resources?)
  end

  defp maybe_put_capability(caps, _key, false), do: caps
  defp maybe_put_capability(caps, key, true), do: Map.put_new(caps, key, %{})
end
