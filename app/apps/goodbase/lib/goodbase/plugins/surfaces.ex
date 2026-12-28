defmodule GoodBase.Plugins.Surfaces do
  @moduledoc """
  Account operations for trusted transports. Adapters implement
  surface(operation, refreshed_scope, binding, input) and return {:ok, fields}
  or {:error, reason}. Adapters own account-scoped resource lookup and domain
  checks. Writes must use the calling transaction for effects and durable intent.
  """
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Authorization, Plugins}
  alias GoodBase.Authorization.{Catalog, Policy}
  alias GoodBase.Plugins.{Activation, ActivationCatalog, Store, SurfaceCatalog}
  @channels %{page: "page", api: "api", mcp: "mcp"}

  @typedoc "A current member with the plugins that are active for their account."
  @type member :: %{scope: Scope.t(), entries: [{struct(), map()}]}

  @doc """
  Loads the member and the account's active plugins from the database, so one
  render can check many links without more queries. Use it for display and drop
  it afterwards. Pages and actions authorize themselves.
  """
  @spec member(term()) :: {:ok, member()} | {:error, term()}
  def member(scope) do
    with {:ok, resolved} <- Authorization.authorize_member(scope),
         :ok <- same_member(scope, resolved),
         :ok <- Store.access(scope.account.id) do
      {:ok, %{scope: Map.merge(scope, resolved), entries: active_entries(scope.account.id)}}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  @doc """
  Discovers active operations allowed for the requested channel. Takes a scope,
  or what `member/1` returned for it.
  """
  def visible(%{entries: entries, scope: scope}, slot) when slot in [:dashboard, :api, :mcp] do
    channel = if slot == :dashboard, do: :page, else: slot

    results =
      for {row, entry} <- entries,
          entry[:surface],
          ops = allowed(scope, row, entry.surface.operations, channel),
          ops != [],
          do: discovery(row, ops)

    {:ok, Enum.sort_by(results, & &1.id)}
  rescue
    _ -> {:error, :unavailable}
  end

  def visible(scope, slot) when slot in [:dashboard, :api, :mcp] do
    with {:ok, member} <- member(scope), do: visible(member, slot)
  end

  def visible(_, _), do: {:error, :not_found}

  @doc "Returns ready surface descriptors for an eligible account, without binding settings."
  def active_entries(account) do
    for row <- Store.rows(account),
        {:ok, entry} <- [ActivationCatalog.lookup(row)],
        do: {row, entry}
  end

  defp allowed(scope, row, operations, channel) do
    for {id, op} <- Enum.sort(operations),
        id in row.capabilities,
        @channels[channel] in op["channels"],
        MapSet.member?(scope.permissions, op["permission"]),
        Policy.check(scope, op["permission"], %{
          plugin_id: row.plugin_id,
          operation: id,
          channel: channel
        }) == :ok,
        do: op
  end

  defp discovery(row, ops) do
    actions = for op <- ops, op["kind"] == "write", do: op["id"]

    pages =
      for op <- ops, p = op["page"] do
        %{
          key: p["key"],
          label: p["label"],
          order: p["order"],
          read: op["id"],
          actions: Enum.filter(p["actions"], &(&1 in actions))
        }
      end

    %{
      id: row.plugin_id,
      generation: row.generation,
      pages: Enum.sort_by(pages, &{&1.order, &1.key}),
      reads: for(op <- ops, op["kind"] == "read", do: op["id"]),
      actions: actions,
      operations: Enum.map(ops, &Map.take(&1, ~w(id kind version input output tool channels)))
    }
  end

  @doc "Executes an approved read and returns the binding generation with its validated data."
  def read(scope, id, key, input, channel),
    do: dispatch(scope, id, key, input, channel, "read", nil)

  @doc "Checks the rendered generation and runs the authorized write inside a permission transaction."
  def write(scope, id, key, generation, input, channel),
    do: dispatch(scope, id, key, input, channel, "write", generation)

  defp dispatch(scope, id, key, input, channel, kind, generation) do
    with {:membership, _} <- Scope.principal(scope),
         false <- Scope.internal?(scope),
         %{surface: surface} <- Plugins.catalog().activation[id],
         %{"kind" => ^kind, "permission" => permission} = op <- surface.operations[key],
         true <- @channels[channel] in op["channels"],
         true <- MapSet.member?(Catalog.names(), permission),
         {:ok, ref} <- active(scope.account.id, id, key) do
      resource = %{plugin_id: id, operation: key, channel: channel}

      authorize(kind, scope, permission, resource, fn resolved ->
        execute(scope, resolved, op, ref, generation, input)
      end)
    else
      {:error, _} = error ->
        error

      principal when is_tuple(principal) or principal in [:invalid, :unauthenticated, true] ->
        {:error, :unauthorized}

      _ ->
        {:error, :not_found}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp execute(scope, resolved, op, ref, generation, input) do
    with :ok <- same_member(scope, resolved),
         :ok <- current(op["kind"], generation, ref),
         {:ok, _} <- recheck(ref, op["id"]),
         true <- SurfaceCatalog.valid?(input, op["input"]) do
      invoke(op, Map.merge(scope, resolved), ref, input)
    else
      false -> {:error, :invalid_input}
      {:error, :stale_binding} -> {:error, :stale}
      {:error, {:unavailable, _}} -> {:error, :unavailable}
      error -> error
    end
  end

  defp same_member(scope, resolved) do
    if Scope.principal(scope) == {:membership, resolved.account_user.id},
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp recheck(ref, key), do: Activation.check(ref, key)

  defp active(account, id, key) do
    row = Store.get(account, id)

    if row.enabled and key in row.capabilities,
      do: {:ok, Activation.reference(row)},
      else: {:error, :not_found}
  end

  defp current("read", _, _), do: :ok
  defp current("write", g, %{generation: g}) when is_binary(g), do: :ok
  defp current(_, _, _), do: {:error, :stale}

  defp authorize("write", scope, permission, resource, fun),
    do: Authorization.permission_transaction(scope, permission, resource, fun)

  defp authorize("read", scope, permission, resource, fun) do
    with {:ok, resolved} <- Authorization.authorize(scope, permission, resource),
         do: fun.(resolved)
  end

  defp invoke(op, scope, ref, input) do
    adapter = Plugins.catalog().by_id[ref.plugin_id].adapter

    with {:ok, data} <- adapter.surface(op["id"], scope, ref, input),
         true <- SurfaceCatalog.valid?(data, op["output"]) do
      {:ok, %{generation: ref.generation, data: data}}
    else
      {:error, reason}
      when reason in [:unauthorized, :not_found, :invalid_input, :unavailable, :stale] ->
        {:error, reason}

      _ ->
        {:error, :callback_failed}
    end
  catch
    _, _ -> {:error, :callback_failed}
  end
end
