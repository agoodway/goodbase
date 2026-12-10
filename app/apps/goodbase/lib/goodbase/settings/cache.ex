defmodule GoodBase.Settings.Cache do
  @moduledoc """
  This node's copy of the settings overrides, in an ETS table that
  `GoodBase.Settings.get/1` reads without a query.

  It loads every override when it starts. A write through `GoodBase.Settings`
  puts the new value here with `put/2` or `delete/1`, then broadcasts on
  `GoodBase.PubSub` so every other node reloads its copy from the database.
  Whenever a setting's value changes on this node, its `on_change` function
  runs here. Only valid values of settings in the catalog are kept.

  It also reloads every override from the database once a minute, so a node
  that missed a broadcast catches up. While the database cannot be read, the
  cache keeps what it has (empty at start, so the app still boots) and tries
  again every 5 seconds.

  Where the table does not exist, as in a Mix task that does not start the
  app, `fetch/1` finds nothing, so settings use config and defaults.
  """
  use GenServer

  import Ecto.Query

  alias GoodBase.{Repo, Settings}
  alias GoodBase.Settings.{Catalog, Override, Setting}

  require Logger

  @table __MODULE__
  @topic "goodbase:settings"
  @reload_ms 60_000
  @retry_ms 5_000

  @doc "Starts the cache."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The cached override of `key`, or `:error` when it has none."
  @spec fetch(String.t()) :: {:ok, term()} | :error
  def fetch(key) do
    case :ets.whereis(@table) do
      :undefined ->
        :error

      table ->
        case :ets.lookup(table, key) do
          [{^key, value}] -> {:ok, value}
          [] -> :error
        end
    end
  end

  @doc "Caches `value` as the override of `key` and tells the other nodes."
  @spec put(String.t(), term()) :: :ok
  def put(key, value), do: change({:put, key, value})

  @doc "Drops the override of `key` and tells the other nodes."
  @spec delete(String.t()) :: :ok
  def delete(key), do: change({:delete, key})

  defp change(message) do
    :ok = GenServer.call(__MODULE__, message)
    Phoenix.PubSub.broadcast(GoodBase.PubSub, @topic, {:settings_changed, node()})
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    :ok = Phoenix.PubSub.subscribe(GoodBase.PubSub, @topic)
    schedule_reload(load())
    {:ok, nil}
  end

  @impl true
  def handle_call({:put, key, value}, _from, state) do
    watching(fn -> :ets.insert(@table, {key, value}) end)
    {:reply, :ok, state}
  end

  def handle_call({:delete, key}, _from, state) do
    watching(fn -> :ets.delete(@table, key) end)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:settings_changed, from}, state) do
    if from != node(), do: watching(&load/0)
    {:noreply, state}
  end

  # The only place that schedules the next reload, so timers never stack.
  def handle_info(:reload, state) do
    schedule_reload(watching(&load/0))
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule_reload(status) do
    case reload_interval(status) do
      ms when is_integer(ms) and ms > 0 -> Process.send_after(self(), :reload, ms)
      _disabled -> :ok
    end
  end

  defp reload_interval(:ok) do
    :goodbase |> Application.get_env(__MODULE__, []) |> Keyword.get(:reload_ms, @reload_ms)
  end

  defp reload_interval(:error) do
    case reload_interval(:ok) do
      ms when is_integer(ms) and ms > 0 -> @retry_ms
      _disabled -> nil
    end
  end

  # Runs `fun`, then the on_change of every setting whose value it changed.
  # Returns what `fun` returned.
  defp watching(fun) do
    watched = for {_source, settings} <- Catalog.grouped(), s <- settings, s.on_change, do: s
    before = Map.new(watched, &{&1.key, Settings.value(&1)})

    result = fun.()

    for setting <- watched, Settings.value(setting) != before[setting.key] do
      run_on_change(setting)
    end

    result
  end

  defp run_on_change(setting) do
    setting.on_change.()
  rescue
    error ->
      Logger.error(
        "on_change of setting #{setting.key} failed: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )
  end

  defp load do
    entries =
      for {key, %{"value" => raw}} <- Repo.all(from o in Override, select: {o.key, o.value}),
          {:ok, setting} <- [Catalog.fetch(key)],
          {:ok, value} <- [Setting.cast(setting, raw)],
          do: {key, value}

    keys = MapSet.new(entries, &elem(&1, 0))
    true = :ets.insert(@table, entries)

    for {key, _value} <- :ets.tab2list(@table), key not in keys, do: :ets.delete(@table, key)
    :ok
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.warning("Settings overrides not loaded, retrying: " <> Exception.message(error))
      :error
  end
end
