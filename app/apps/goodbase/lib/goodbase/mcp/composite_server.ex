defmodule GoodBase.MCP.CompositeServer do
  @moduledoc """
  An `Arbor.MCP.Server.Handler` that composes a `GoodBase.MCP.Server` with
  extra `GoodBase.MCP.Tools` components registered through config
  (`:extra_mcp_components` or `GoodBase.MCP` `components:`).

  `GoodBase.MCP.Supervisor` uses this handler for extra components, operation
  middleware, account plugin filtering, prompts, templates and ordinary resources.
  """

  use Arbor.MCP.Server.Handler

  alias Arbor.MCP.Error
  alias Arbor.MCP.Server.DSL.Builder
  alias GoodBase.MCP
  alias GoodBase.MCP.{Context, Middleware, PluginTool, Policy, Result}
  alias GoodBase.Plugins.Access

  @doc "Delegates server info to the configured `GoodBase.MCP.server/0`."
  @spec __server_info__() :: map() | nil
  def __server_info__, do: MCP.server().__server_info__()

  @doc "Delegates server instructions to the configured `GoodBase.MCP.server/0`."
  @spec __server_instructions__() :: String.t() | nil
  def __server_instructions__, do: MCP.server().__server_instructions__()

  @doc "Merges server capabilities with tools and views from extra components."
  @spec __server_capabilities__() :: map()
  def __server_capabilities__, do: capabilities(MCP.server(), MCP.components())

  @doc false
  @spec capabilities(module(), [module()]) :: map()
  def capabilities(server, components) do
    extras = components -- server.__goodbase_mcp_components__()
    merge_capabilities(server.__server_capabilities__(), extras)
  end

  @impl GenServer
  def init({server, extra_components}) do
    with {:ok, inner} <- server.init([]) do
      server_info = server.__mcp_dsl_component__()
      extra_infos = Enum.map(extra_components, &{&1, &1.__mcp_dsl_component__()})

      server_tools = Enum.map(server_info.tools, &tool_handler(&1, server))

      extra_tools =
        for {mod, info} <- extra_infos, entry <- info.tools, do: {entry.definition, mod}

      all_tools = server_tools ++ extra_tools
      infos = [server_info | Enum.map(extra_infos, &elem(&1, 1))]

      bridges =
        for entry <- entries(infos, :tools),
            PluginTool.bridge(entry),
            into: MapSet.new(),
            do: entry.id

      server_resources = Enum.map(server_info.resources, &{&1.definition, server})

      extra_resources =
        for {mod, info} <- extra_infos, entry <- info.resources, do: {entry.definition, mod}

      all_resources = server_resources ++ extra_resources

      {:ok,
       %{
         server: server,
         audience: server.__goodbase_mcp_audience__(),
         bridges: bridges,
         prompts: entries(infos, :prompts),
         templates: entries(infos, :resource_templates),
         extra_components: extra_components,
         inner: inner,
         catalog: %{
           server: server,
           tools: Enum.map(all_tools, &elem(&1, 0)),
           resources: Enum.map(all_resources, &elem(&1, 0))
         },
         tools_by_name: Map.new(all_tools, fn {def_, _mod} -> {def_.name, def_} end),
         tool_handlers: Map.new(all_tools, fn {def_, mod} -> {def_.name, mod} end),
         resource_handlers: Map.new(all_resources, fn {def_, mod} -> {def_.uri, mod} end)
       }}
    end
  end

  defp tool_handler(entry, server) do
    handler = if PluginTool.bridge(entry), do: entry.module, else: server
    {entry.definition, handler}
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
    MCP.Server.list_page(state.catalog, :tools, cursor, state)
  end

  @impl Arbor.MCP.Server.Handler
  def handle_get_tool(name, state) do
    tool = if accessible?(state, name), do: Map.get(state.tools_by_name, name)
    {:ok, tool, state}
  end

  @impl Arbor.MCP.Server.Handler
  def handle_call_tool(name, arguments, state) do
    rule = Policy.rules(state.audience)[name]

    with module when not is_nil(module) <- Map.get(state.tool_handlers, name),
         true <- name not in state.bridges or visible?(state, name),
         {:ok, ref} <- pin(name, rule) do
      call_tool(module, name, arguments, state, ref, rule)
    else
      _ -> unknown(name, state)
    end
  end

  defp unknown(name, state),
    do: {:error, Error.protocol_error(-32_602, "Unknown tool: #{name}"), state}

  defp pin(name, %{registration: %{policy_actions: actions}} = rule) when is_map(actions) do
    context = Context.current()

    if rule.scope in context.oauth_scopes,
      do: MCP.pin_policy(name, rule, context.scope),
      else: {:error, :unavailable}
  end

  defp pin(_, %{registration: %{} = row, permission: permission, scope: required}) do
    context = Context.current()

    if required in context.oauth_scopes,
      do: Access.authorize(context.scope, row, permission),
      else: {:error, :unavailable}
  end

  defp pin(_, _), do: {:ok, nil}

  defp call_tool(module, name, arguments, state, ref, rule) do
    # Arbor merges params._meta into the arguments after the plug checks the raw input.
    arguments = if name in state.bridges, do: Map.delete(arguments, "_meta"), else: arguments

    Middleware.run(%{kind: :tool, name: name, arguments: arguments}, fn req ->
      cond do
        name in state.bridges and not same_generation?(arguments, req.arguments) ->
          {:ok, Result.error("Invalid plugin generation"), state.inner}

        match?({:policy, _, _}, ref) ->
          call_policy(module, name, req.arguments, state.inner, ref, rule)

        native_write?(ref, rule) ->
          call_plugin_write(module, name, req.arguments, state.inner, ref, rule)

        not is_nil(ref) and not Access.current?(ref) ->
          unknown(name, state.inner)

        true ->
          module.handle_call_tool(name, req.arguments, state.inner)
      end
    end)
    |> rewrap(state)
  end

  defp native_write?(ref, rule), do: not is_nil(ref) and match?(%{scope: "mcp:write"}, rule)

  defp call_policy(module, name, arguments, inner, ref, rule) do
    if pin(name, rule) == {:ok, ref},
      do: module.handle_call_tool(name, arguments, inner),
      else: unknown(name, inner)
  end

  @doc "Marks a native write error for one retry after the permission transaction rolls back."
  @spec retry_write(map()) :: map()
  def retry_write(%{isError: true} = error), do: Map.put(error, :plugin_write_retry, true)

  defp call_plugin_write(module, name, arguments, inner, ref, rule) do
    row = rule.registration
    resource = %{plugin_id: row.plugin_id, operation: row.capability, channel: row.kind}
    scope = Context.current().scope

    attempt = fn ->
      GoodBase.Authorization.permission_transaction(scope, rule.permission, resource, fn _ ->
        run_plugin_write(module, name, arguments, inner, ref)
      end)
    end

    retries = if GoodBase.Repo.managed_transaction?(), do: 0, else: 1
    plugin_write_result(attempt, retries, name, inner)
  end

  defp plugin_write_result(attempt, retries, name, inner) do
    case attempt.() do
      {:error, {:retry, _}} when retries > 0 ->
        plugin_write_result(attempt, retries - 1, name, inner)

      {:error, {:retry, error_result}} ->
        error_result

      {:ok, ok_result} ->
        ok_result

      {:error, {:mcp, error_result}} ->
        error_result

      {:error, _} ->
        unknown(name, inner)
    end
  end

  defp run_plugin_write(module, name, arguments, inner, ref) do
    if Access.current?(ref) do
      classify_write_result(module.handle_call_tool(name, arguments, inner))
    else
      {:error, :stale}
    end
  end

  defp classify_write_result({:ok, %{isError: true, plugin_write_retry: true} = error, state}),
    do: {:error, {:retry, {:ok, Map.delete(error, :plugin_write_retry), state}}}

  defp classify_write_result({:ok, %{isError: true}, _} = result), do: {:error, {:mcp, result}}

  defp classify_write_result({:ok, %{"isError" => true}, _} = result),
    do: {:error, {:mcp, result}}

  defp classify_write_result({:ok, _, _} = result), do: {:ok, result}
  defp classify_write_result({:error, _, _} = result), do: {:error, {:mcp, result}}

  defp accessible?(state, name) do
    if name in state.bridges or match?(%{registration: %{}}, Policy.rules(state.audience)[name]),
      do: visible?(state, name),
      else: true
  end

  defp same_generation?(original, updated),
    do: is_map(updated) and original["generation"] === updated["generation"]

  @impl Arbor.MCP.Server.Handler
  def handle_list_resources(cursor, state) do
    MCP.Server.list_page(state.catalog, :resources, cursor, state)
  end

  @impl Arbor.MCP.Server.Handler
  def handle_read_resource(uri, state) do
    key = Policy.resource_key(Policy.rules(state.audience), uri)

    case accessible?(state, key) &&
           (Map.get(state.resource_handlers, uri) || handler(state.templates, key)) do
      missing when missing in [nil, false] ->
        {:error, Error.protocol_error(-32_002, "Resource not found: #{uri}"), state}

      module when module == state.server ->
        module.handle_read_resource(uri, state.inner) |> rewrap(state)

      module ->
        MCP.Server.read_resource(uri, fn -> module.handle_read_resource(uri, state.inner) end)
        |> rewrap(state)
    end
  end

  defp entries(infos, key), do: Enum.flat_map(infos, &Map.fetch!(&1, key))

  defp handler(entries, key),
    do: Enum.find_value(entries, fn entry -> if entry.id == key, do: entry.module end)

  defp visible?(state, key),
    do: Policy.callable?(Policy.rules(state.audience), key, Context.current())

  @impl Arbor.MCP.Server.Handler
  def handle_list_resource_templates(cursor, state) do
    entries = for entry <- state.templates, visible?(state, entry.id), do: entry.definition
    Builder.list_page(entries, cursor, nil, state)
  end

  @impl Arbor.MCP.Server.Handler
  def handle_list_prompts(cursor, state) do
    entries =
      for entry <- state.prompts, visible?(state, "prompt:" <> entry.id), do: entry.definition

    Builder.list_page(entries, cursor, nil, state)
  end

  @impl Arbor.MCP.Server.Handler
  def handle_get_prompt(name, args, state) do
    case accessible?(state, "prompt:" <> name) && handler(state.prompts, name) do
      missing when missing in [nil, false] ->
        {:error, Error.protocol_error(-32_601, "Unknown prompt"), state}

      module ->
        Middleware.run(%{kind: :prompt, name: name, arguments: args}, fn req ->
          module.handle_get_prompt(name, req.arguments, state.inner)
        end)
        |> rewrap(state)
    end
  end

  defp rewrap({:ok, value, new_inner}, state), do: {:ok, value, %{state | inner: new_inner}}

  defp rewrap({:error, reason, new_inner}, state),
    do: {:error, reason, %{state | inner: new_inner}}

  defp merge_capabilities(base, extras) do
    infos = Enum.map(extras, & &1.__mcp_dsl_component__())
    has_tools? = Enum.any?(infos, &(&1.tools != []))
    has_resources? = Enum.any?(infos, &(&1.resources != [] or &1.resource_templates != []))

    base
    |> maybe_put_capability("prompts", Enum.any?(infos, &(&1.prompts != [])))
    |> maybe_put_capability("tools", has_tools?)
    |> maybe_put_capability("resources", has_resources?)
  end

  defp maybe_put_capability(caps, _key, false), do: caps
  defp maybe_put_capability(caps, key, true), do: Map.put_new(caps, key, %{})
end

defmodule GoodBase.MCP.CompositeServer.Admin do
  @moduledoc false
  use Arbor.MCP.Server.Handler

  alias GoodBase.MCP
  alias GoodBase.MCP.CompositeServer

  # Arbor calls these without handler state on server/discover.
  def __server_info__, do: MCP.admin_server().__server_info__()
  def __server_instructions__, do: MCP.admin_server().__server_instructions__()

  def __server_capabilities__,
    do: CompositeServer.capabilities(MCP.admin_server(), MCP.admin_components())

  @impl GenServer
  defdelegate init(args), to: CompositeServer

  @impl true
  defdelegate handle_initialize(params, state), to: CompositeServer
  @impl true
  defdelegate handle_list_tools(cursor, state), to: CompositeServer
  @impl true
  defdelegate handle_get_tool(name, state), to: CompositeServer
  @impl true
  defdelegate handle_call_tool(name, arguments, state), to: CompositeServer
  @impl true
  defdelegate handle_list_resources(cursor, state), to: CompositeServer
  @impl true
  defdelegate handle_read_resource(uri, state), to: CompositeServer
  @impl true
  defdelegate handle_list_resource_templates(cursor, state), to: CompositeServer
  @impl true
  defdelegate handle_list_prompts(cursor, state), to: CompositeServer
  @impl true
  defdelegate handle_get_prompt(name, args, state), to: CompositeServer
end
