defmodule GoodBase.MCP.ClientCapabilities do
  @moduledoc """
  Resolves the capabilities of the current MCP request. Modern clients declare
  them on every message. Legacy clients declare them once, at initialization.

  Install `middleware/0` on each mounted runtime. Arbor owns session lifetimes:
  a saved declaration is usable only while Arbor confirms that the original
  lease is live and initialization has committed. Retired declarations are
  reclaimed under cache pressure or when the supervisor stops. A full cache
  or a declaration over 64 KiB falls back to text starting at discovery.
  """

  @behaviour Arbor.MCP.Server.Middleware

  alias Arbor.MCP.Server.{Context, Runtime}
  alias Arbor.MCP.SessionManager

  # Bound retained input independently of session churn and transport limits.
  @max_profiles 256
  @max_profile_bytes 65_536

  @doc "Builds the Arbor middleware in the supervisor that owns the runtime child spec."
  @spec middleware() :: {module(), :ets.tid()}
  def middleware, do: {__MODULE__, :ets.new(__MODULE__, [:public, :set])}

  @doc "Returns the active declaration, or an empty map for text-only fallback."
  @spec current() :: map()
  def current do
    case Context.current() do
      %{era: :modern, client_capabilities: capabilities} when is_map(capabilities) ->
        capabilities

      %{era: :legacy, session_id: id} = context when is_binary(id) ->
        legacy(context)

      _other ->
        %{}
    end
  end

  @impl true
  def call(
        %{method: "initialize", context: %{era: :legacy}, params: %{"capabilities" => caps}} = req,
        next,
        table
      )
      when map_size(caps) > 0 do
    with true <- :erlang.external_size(caps) <= @max_profile_bytes,
         {:ok, key} <- reserve(table, req.context) do
      try do
        with {:ok, _} = result <- next.(req) do
          :ets.update_element(table, key, {2, caps})
          result
        end
      after
        :ets.delete_object(table, {key, :pending})
      end
    else
      _unavailable -> next.(put_in(req.params["capabilities"], %{}))
    end
  end

  def call(%{context: %{era: :legacy}} = request, next, table) do
    Process.put(__MODULE__, table)

    try do
      next.(request)
    after
      Process.delete(__MODULE__)
    end
  end

  def call(request, next, _table), do: next.(request)

  defp legacy(context) do
    with table when not is_nil(table) <- Process.get(__MODULE__),
         {:ok, service} <- Runtime.service(:sessions),
         identity = Map.take(context, [:principal_id, :tenant_id]),
         {:ok, lease} <-
           SessionManager.ensure_initialized_session(service, context.session_id, identity, []),
         [{_key, capabilities}] when is_map(capabilities) <- :ets.lookup(table, {service, lease}) do
      capabilities
    else
      _unavailable -> %{}
    end
  end

  defp reserve(table, context) do
    identity = Map.take(context, [:principal_id, :tenant_id])

    with {:ok, service} <- Runtime.service(:sessions),
         {:ok, lease} <- SessionManager.ensure_session(service, context.session_id, identity, []) do
      if :ets.info(table, :size) >= @max_profiles, do: reclaim(table, service)

      # Count concurrent initializations before letting discovery promise the profile.
      key = {service, lease}
      :ets.insert(table, {key, :pending})

      if :ets.info(table, :size) <= @max_profiles do
        {:ok, key}
      else
        :ets.delete(table, key)
        :full
      end
    end
  end

  defp reclaim(table, service) do
    for [{owner, lease} = key] <- :ets.match(table, {:"$1", :_}),
        owner != service or
          SessionManager.get_session(owner, lease, []) == {:error, :stale_session_lease} do
      :ets.delete(table, key)
    end
  end
end
