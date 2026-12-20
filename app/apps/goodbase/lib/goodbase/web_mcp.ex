defmodule GoodBase.WebMCP do
  @moduledoc """
  Explicitly enabled browser tools, independent of OAuth MCP. The caller must
  supply a freshly resolved interactive scope and a server-owned page allowlist.
  """
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Audit, Authorization, Repo}
  alias GoodBase.WebMCP.{Hooks, Registry, Schema}

  @doc "Lists only public descriptors for this page and scope."
  @spec list(Scope.t() | nil, [String.t()], [String.t()]) :: map()
  def list(scope, allowed, writes \\ []) do
    tools =
      for tool <- Registry.available(scope, allowed, writes) do
        %{
          "name" => tool.name,
          "description" => description(tool),
          "inputSchema" => tool.input_schema
        }
      end

    %{"tools" => tools}
  end

  defp description(%{read_only: true} = tool), do: tool.description
  defp description(tool), do: "Request confirmation for: " <> tool.description

  @doc "Runs one authorized read and reports only its duration, known name and outcome."
  @spec call(Scope.t() | nil, [String.t()], term(), term()) :: map()
  def call(scope, allowed, name, args) do
    {reply, nil} = request(scope, allowed, [], name, args)
    reply
  end

  @doc "Runs a read or returns a server-held proposal for a separate user submission."
  @spec request(Scope.t() | nil, [String.t()], [String.t()], term(), term()) ::
          {map(), map() | nil}
  def request(scope, allowed, writes, name, args) do
    start = System.monotonic_time()
    tool = Enum.find(Registry.available(scope, allowed, writes), &(&1.name == name))
    {result, pending} = dispatch(tool, args, scope)
    metadata = if tool, do: %{name: tool.name}, else: %{}

    outcome =
      case result do
        {:ok, _} -> :ok
        {:error, reason} -> reason
      end

    :telemetry.execute(
      [:goodbase, :web_mcp, :call],
      %{duration: System.monotonic_time() - start},
      Map.put(metadata, :outcome, outcome)
    )

    {reply(result), pending}
  end

  defp dispatch(nil, _, _), do: {{:error, :unavailable}, nil}

  defp dispatch(tool, args, scope) do
    with true <- Schema.valid?(tool.input_schema, args),
         true <- tool.read_only or reviewable?(args),
         :ok <- Hooks.check_call(scope, tool) do
      if tool.read_only, do: {execute(tool, args, scope), nil}, else: propose(tool, args, scope)
    else
      false -> {{:error, :invalid}, nil}
      {:error, _} = error -> {error, nil}
    end
  end

  defp propose(tool, args, scope) do
    pending = %{
      id: Ecto.UUID.generate(),
      tool: tool,
      args: args,
      identity: identity(scope),
      account: scope.account.name,
      expires: System.monotonic_time(:second) + 120
    }

    {{:ok, %{"status" => "pending_confirmation"}}, pending}
  end

  defp reviewable?(args) do
    json = Jason.encode!(args)
    byte_size(json) <= 8192 and not Regex.match?(~r/[\x{202A}-\x{202E}\x{2066}-\x{2069}]/u, json)
  end

  defp identity(scope), do: {scope.user.id, scope.account.id, scope.account_user.id}

  @doc "Submits a server-held proposal under the account permission lock. Never deserialize a proposal from the client."
  @spec confirm(Scope.t() | nil, [String.t()], map()) :: map()
  def confirm(scope, writes, pending) do
    tool = pending.tool

    with true <- System.monotonic_time(:second) < pending.expires,
         true <- tool in Registry.available(scope, [], writes),
         true <- identity(scope) == pending.identity,
         {:ok, data} <-
           Authorization.account_write_transaction(scope, tool.permission, fn resolved ->
             commit(Map.merge(scope, resolved), pending)
           end) do
      reply({:ok, data})
    else
      {:error, reason} when reason in [:failed, :invalid] -> reply({:error, reason})
      _ -> reply({:error, :unavailable})
    end
  catch
    _, _ -> reply({:error, :failed})
  end

  defp commit(scope, pending) do
    receipt = %{
      id: Ecto.UUID.dump!(pending.id),
      user_id: Ecto.UUID.dump!(scope.user.id),
      account_id: Ecto.UUID.dump!(scope.account.id),
      tool: pending.tool.name,
      inserted_at: DateTime.utc_now()
    }

    with true <-
           identity(scope) == pending.identity and
             System.monotonic_time(:second) < pending.expires,
         :ok <- Hooks.check_call(scope, pending.tool),
         :ok <- Hooks.check_write(scope, pending.tool),
         {1, _} <- Repo.insert_all("webmcp_writes", [receipt], on_conflict: :nothing),
         {:ok, data} <- execute(pending.tool, pending.args, scope),
         :ok <- Hooks.completed(scope, pending) do
      Audit.log(scope, "webmcp.submitted", {"webmcp_write", pending.id},
        metadata: %{"tool" => pending.tool.name}
      )

      {:ok, data}
    else
      {:error, _} = error -> error
      _ -> {:error, :unavailable}
    end
  end

  defp execute(tool, args, scope) do
    if Schema.valid?(tool.input_schema, args) do
      tool.provider.call(tool.name, args, scope) |> projection()
    else
      {:error, :invalid}
    end
  catch
    _, _ -> {:error, :failed}
  end

  defp projection({:ok, data} = result) when is_map(data),
    do: if(json?(data), do: result, else: {:error, :failed})

  defp projection({:error, reason} = result) when reason in [:invalid, :unavailable, :failed],
    do: result

  defp projection(_), do: {:error, :failed}

  defp json?(map) when is_map(map) and not is_struct(map),
    do:
      Enum.all?(map, fn {key, value} -> is_binary(key) and String.valid?(key) and json?(value) end)

  defp json?(list) when is_list(list), do: Enum.all?(list, &json?/1)
  defp json?(value) when is_binary(value), do: String.valid?(value)
  defp json?(value), do: is_number(value) or is_boolean(value) or is_nil(value)

  defp reply({:ok, data}), do: %{"ok" => true, "data" => data}
  defp reply({:error, reason}), do: %{"ok" => false, "error" => Atom.to_string(reason)}
end
