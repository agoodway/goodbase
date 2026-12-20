defmodule GoodBase.Plugins.Cache do
  @moduledoc false
  use GenServer
  alias GoodBase.{Plugins, Repo}
  alias GoodBase.Plugins.Store

  @topic "goodbase:plugin_installations"
  @installation_ttl_ms 5_000

  @doc "Starts the protected ETS owner."
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    tab = :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, tab, {:continue, :subscribe}}
  end

  @impl true
  def handle_continue(:subscribe, tab) do
    try do
      Phoenix.PubSub.subscribe(GoodBase.PubSub, @topic)
    catch
      _, _ -> :ok
    end

    {:noreply, tab}
  end

  @doc "Pins a derived selection to account, generation, revision and contract."
  def key(row), do: {row.account_id, row.plugin_id, row.generation, row.revision, row.contract_id}

  @doc "Intersects approvals with admitted IDs after the authoritative read."
  def approved(row, entry) do
    k = key(row)

    case :ets.lookup(__MODULE__, k) do
      [{_, caps}] ->
        caps

      [] ->
        caps = MapSet.intersection(MapSet.new(row.capabilities), MapSet.new(entry.capabilities))
        unless Repo.in_transaction?(), do: GenServer.cast(__MODULE__, {:put, k, caps})
        caps
    end
  rescue
    ArgumentError -> MapSet.new(row.capabilities)
  end

  @doc """
  Cached, fail-closed check for whether an installation-scoped plugin is
  currently active on the deployed contract.

  Non-installation plugins return `true` (they are gated per account).
  Misses refresh from `GoodBase.Plugins.Store` and are cached in ETS with
  PubSub invalidation on `goodbase:plugins` plus a short safety TTL, avoiding
  per-render database queries. Any read failure fails closed (`false`).
  """
  @spec installation_enabled?(String.t()) :: boolean()
  def installation_enabled?(plugin_id) when is_binary(plugin_id) do
    case Plugins.current().by_id[plugin_id] do
      nil ->
        false

      %{activation: mode} when mode in [:account, :managed] ->
        true

      %{contract_id: contract} ->
        if Repo.in_transaction?() do
          installation_active_in_db?(plugin_id, contract)
        else
          cached_installation_enabled?(plugin_id, contract)
        end

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def installation_enabled?(_), do: false

  defp cached_installation_enabled?(plugin_id, contract) do
    k = {:installation, plugin_id, contract}
    now = System.monotonic_time(:millisecond)

    case safe_lookup(k) do
      [{_, {enabled?, expires_at}}] when now < expires_at ->
        enabled?

      _ ->
        enabled? = installation_active_in_db?(plugin_id, contract)
        put_installation(k, {enabled?, now + @installation_ttl_ms})
        enabled?
    end
  end

  defp installation_active_in_db?(plugin_id, contract) do
    case Store.installation(plugin_id) do
      %{enabled: true, status: :active, mode: :installation, contract_id: ^contract} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp safe_lookup(k) do
    :ets.lookup(__MODULE__, k)
  rescue
    ArgumentError -> []
  end

  defp put_installation(k, value) do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:put, k, value})
  end

  @doc "Synchronously evicts cached installation state for `plugin_id` on this node."
  @spec evict_installation(String.t()) :: :ok
  def evict_installation(plugin_id) when is_binary(plugin_id) do
    if Process.whereis(__MODULE__) do
      GenServer.call(__MODULE__, {:evict_installation, plugin_id})
    else
      :ok
    end
  catch
    :exit, _ -> :ok
  end

  @doc "Drops derived entries for one account."
  def evict(account), do: GenServer.cast(__MODULE__, {:evict, account})
  @doc "Drops keys absent from the last complete sweep."
  def prune(keys), do: GenServer.cast(__MODULE__, {:prune, keys})

  @impl true
  def handle_call({:evict_installation, plugin_id}, _from, tab) do
    delete_installation(tab, plugin_id)
    {:reply, :ok, tab}
  end

  @impl true
  def handle_cast({:put, k, value}, tab) do
    :ets.insert(tab, {k, value})
    {:noreply, tab}
  end

  def handle_cast({:evict, a}, tab) do
    :ets.match_delete(tab, {{a, :_, :_, :_, :_}, :_})
    {:noreply, tab}
  end

  def handle_cast({:prune, keys}, tab) do
    for {k, _} <- :ets.tab2list(tab),
        not match?({:installation, _, _}, k) and not MapSet.member?(keys, k) do
      :ets.delete(tab, k)
    end

    {:noreply, tab}
  end

  @impl true
  def handle_info({:installation_changed, plugin_id}, tab) do
    delete_installation(tab, plugin_id)
    {:noreply, tab}
  end

  def handle_info({:binding_changed, nil, plugin_id, _}, tab) do
    delete_installation(tab, plugin_id)
    {:noreply, tab}
  end

  def handle_info(_message, tab), do: {:noreply, tab}

  defp delete_installation(tab, plugin_id) do
    :ets.match_delete(tab, {{:installation, plugin_id, :_}, :_})
  end
end
