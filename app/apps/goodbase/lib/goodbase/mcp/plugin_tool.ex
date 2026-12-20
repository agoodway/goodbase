defmodule GoodBase.MCP.PluginTool do
  @moduledoc """
  Static account tool bindings. Register the component like any other
  GoodBase.MCP.Tools module. Writes take the generation returned by a read.
  """

  alias GoodBase.MCP.{Context, Policy, Result}
  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Store, SurfaceCatalog, Surfaces}

  @doc "Builds the closed Arbor input and structured result schemas for a bridge."
  @spec schemas(map()) :: {map(), map()}
  def schemas(contract) do
    fields = Map.new(contract.input, fn {key, type} -> {key, %{"type" => type}} end)
    generation = %{"type" => "string"}

    input =
      if contract.kind == :write, do: Map.put(fields, "generation", generation), else: fields

    data = Map.new(contract.output, fn {key, type} -> {key, %{"type" => type}} end)
    {object(input), object(%{"generation" => generation, "data" => object(data)})}
  end

  defp object(properties) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => Enum.sort(Map.keys(properties)),
      "additionalProperties" => false
    }
  end

  @doc "Returns the static plugin contract for a tool entry, or nil for a legacy tool."
  @spec bridge(map()) :: map() | nil
  def bridge(%{module: module, id: name}) do
    if function_exported?(module, :__mcp_plugin_tools__, 0),
      do: module.__mcp_plugin_tools__()[name]
  end

  @doc "Checks both directions of the static tool mapping before publishing account rules."
  @spec admit([map()], Policy.rules(), Policy.audience()) ::
          {:ok, Policy.rules()} | {:error, String.t()}
  def admit(tools, rules, :admin) do
    if Enum.any?(tools, &bridge/1),
      do: {:error, "plugin tools require the account server"},
      else: {:ok, rules}
  end

  def admit(tools, rules, :account) do
    surfaces = Plugins.surfaces()
    entries = Map.new(tools, &{&1.id, &1})

    expected =
      for {id, surface} <- surfaces,
          {_, op} <- surface.operations,
          name = op["tool"],
          into: %{},
          do: {name, {id, op}}

    with :ok <- only_tools(entries, rules),
         :ok <- validate_expected(expected, entries, rules) do
      drop_missing(tools, expected, surfaces, rules)
    end
  end

  defp only_tools(entries, rules) do
    Enum.find_value(rules, :ok, fn {name, rule} ->
      if plugin?(rule) and not Map.has_key?(entries, name),
        do: {:error, "plugin permission on non-tool MCP entry #{name}"}
    end)
  end

  defp validate_expected(expected, entries, rules) do
    Enum.find_value(expected, :ok, fn {name, {id, op}} ->
      unless matches?(entries[name], rules[name], id, op),
        do: {:error, "invalid or missing MCP bridge for #{id}.surfaces.#{op["id"]}.tool #{name}"}
    end)
  end

  defp contract(id, op) do
    %{
      plugin: id,
      operation: op["id"],
      version: op["version"],
      kind: if(op["kind"] == "read", do: :read, else: :write),
      input: op["input"],
      output: op["output"]
    }
  end

  defp matches?(nil, _, _, _), do: false

  defp matches?(entry, rule, id, op) do
    contract = contract(id, op)

    bridge(entry) === contract and
      entry.module.__mcp_access_kinds__()[entry.id] == :tool and
      {entry.id, contract.kind, op["permission"], false} in entry.module.__mcp_access__() and
      rule.permission == op["permission"] and
      {entry.definition.inputSchema, entry.definition.outputSchema} === schemas(contract)
  end

  defp drop_missing(tools, expected, surfaces, rules) do
    Enum.reduce_while(tools, {:ok, rules}, fn entry, {:ok, acc} = result ->
      name = entry.id
      bridge = bridge(entry)

      cond do
        Map.has_key?(expected, name) ->
          {:cont, result}

        bridge && get_in(surfaces, [bridge.plugin, :missing, bridge.operation]) ->
          {:cont, {:ok, Map.delete(acc, name)}}

        bridge || plugin?(acc[name]) ->
          {:halt, {:error, "unbound MCP plugin tool #{name}"}}

        true ->
          {:cont, result}
      end
    end)
  end

  @doc "Identifies access rules reserved for admitted plugin operations."
  @spec plugin?(term()) :: boolean()
  def plugin?(%{permission: "plugin:" <> _}), do: true
  def plugin?(_), do: false

  @doc "Resolves active account tools with current grants and resource policies once per list."
  @spec visible(map(), map()) :: map()
  def visible(rules, scope) do
    with true <- Enum.any?(rules, fn {_, rule} -> plugin?(rule) end),
         {:ok, plugins} <- Surfaces.visible(scope, :mcp) do
      for plugin <- plugins,
          op <- plugin.operations,
          into: %{},
          do: {op["tool"], {plugin.generation, op}}
    else
      _ -> %{}
    end
  end

  @doc "Distinguishes unavailable tools from permission refusals in a batch."
  @spec active(map()) :: MapSet.t()
  def active(scope) do
    case Store.safe(fn -> active_names(scope.account.id) end) do
      {:error, _} -> MapSet.new()
      names -> names
    end
  end

  defp active_names(account_id) do
    for :ok <- [Store.access(account_id)],
        {row, entry} <- Surfaces.active_entries(account_id),
        {key, op} <- entry.surface.operations,
        key in row.capabilities,
        op["tool"],
        into: MapSet.new(),
        do: op["tool"]
  end

  @doc "Checks raw arguments before middleware and rejects stale batches before dispatch."
  @spec valid_arguments?(term(), {String.t(), map()}, boolean()) :: boolean()
  def valid_arguments?(args, {generation, %{"kind" => "write"} = op}, batch?) do
    is_map(args) and is_binary(args["generation"]) and
      (not batch? or args["generation"] == generation) and
      SurfaceCatalog.valid?(Map.delete(args, "generation"), op["input"])
  end

  def valid_arguments?(args, {_, op}, _), do: SurfaceCatalog.valid?(args, op["input"])

  @doc "Runs an admitted bridge in the current MCP request process."
  @spec run(String.t(), map(), map(), term()) :: {:ok, map(), term()}
  def run(name, contract, args, state) do
    context = Context.current()

    result =
      with %{scope: required, permission: permission} <- Policy.rules()[name],
           true <- required in context.oauth_scopes,
           %{surface: surface} <- Plugins.catalog().activation[contract.plugin],
           %{"tool" => ^name, "permission" => ^permission} = op <-
             surface.operations[contract.operation],
           ^contract <- contract(contract.plugin, op),
           {:ok, value} <- dispatch(contract, context.scope, args) do
        Result.ok(value)
      else
        {:error, :stale} ->
          Result.error("Plugin configuration changed. Read again before writing.")

        _ ->
          Result.error("Plugin operation unavailable or invalid.")
      end

    {:ok, result, state}
  end

  defp dispatch(%{kind: :read} = contract, scope, args),
    do: Surfaces.read(scope, contract.plugin, contract.operation, args, :mcp)

  defp dispatch(%{kind: :write} = contract, scope, args) do
    {generation, input} = Map.pop(args, "generation")
    Surfaces.write(scope, contract.plugin, contract.operation, generation, input, :mcp)
  end
end
