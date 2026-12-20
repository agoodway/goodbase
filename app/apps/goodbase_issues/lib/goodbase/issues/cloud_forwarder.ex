defmodule GoodBase.Issues.CloudForwarder do
  @moduledoc """
  Forwards normalized `GoodBase.Issues.Event` payloads to GoodIssues Cloud via
  `GoodissuesEx.create_error/2`, independently of local Postgres persistence.

  Uses an ETS admission counter with `GoodBase.Issues.TaskSupervisor` so cloud
  slowdowns never block callers or accumulate unbounded tasks. The same ETS
  table caches muted error fingerprints (loaded at boot and synced across nodes
  over `GoodBase.PubSub`) so muted errors skip cloud forwarding without touching
  Postgres on the hot path.
  """
  use GenServer

  import Ecto.Query

  require Logger

  alias GoodBase.Issues.{Config, Error, Event}
  alias GoodBase.Repo

  @dropped [:goodbase_issues, :cloud, :dropped]
  @failed [:goodbase_issues, :cloud, :failed]
  @muted [:goodbase_issues, :cloud, :muted]
  @muted_topic "goodbase:issues:muted"
  @default_reload_ms 60_000
  @default_retry_ms 5_000

  @doc "Starts the cloud forwarder admission-table owner."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  @doc """
  Returns whether `fingerprint` is currently cached as muted in ETS.

  Never queries the database, so cloud forwarding stays fault-isolated when
  Postgres is unavailable.
  """
  @spec muted?(String.t(), atom()) :: boolean()
  def muted?(fingerprint, table \\ __MODULE__) when is_binary(fingerprint) and is_atom(table) do
    :ets.member(table, {:muted, fingerprint})
  rescue
    ArgumentError -> false
  end

  @doc """
  Updates the muted-fingerprint ETS cache on this node and broadcasts the
  change across the cluster over `GoodBase.PubSub`.
  """
  @spec set_muted(String.t(), boolean(), atom()) :: :ok
  def set_muted(fingerprint, muted?, table \\ __MODULE__)
      when is_binary(fingerprint) and is_boolean(muted?) and is_atom(table) do
    put_muted_ets(table, fingerprint, muted?)

    if table == __MODULE__ and Process.whereis(GoodBase.PubSub) != nil do
      _ =
        Phoenix.PubSub.broadcast(
          GoodBase.PubSub,
          @muted_topic,
          {:muted_changed, node(), fingerprint, muted?}
        )
    end

    :ok
  end

  @doc """
  Reloads all muted fingerprints from `issues_errors` into the ETS cache.

  Returns `:ok` on success or `:error` when Postgres is temporarily
  unavailable, so callers and boot stay resilient during database outages.
  """
  @spec reload_muted(atom()) :: :ok | :error
  def reload_muted(table \\ __MODULE__) when is_atom(table) do
    fingerprints =
      from(e in Error, where: e.muted == true, select: e.fingerprint)
      |> Repo.all(log: false, telemetry_event: nil)

    muted_set = MapSet.new(fingerprints)

    for fp <- fingerprints do
      :ets.insert(table, {{:muted, fp}, true})
    end

    for {{:muted, fp}, _val} <- :ets.tab2list(table), not MapSet.member?(muted_set, fp) do
      :ets.delete(table, {:muted, fp})
    end

    :ok
  rescue
    DBConnection.OwnershipError -> :ok
    _error -> :error
  end

  @doc """
  Forwards an event to GoodIssues Cloud when cloud credentials are configured
  and the error fingerprint is not muted.

  Returns `:muted` when the fingerprint is muted, `:disabled` when cloud
  forwarding is off or unconfigured, `:ok` on dispatch or sync success,
  `:dropped` when saturated, or `{:error, reason}`.
  """
  @spec forward(Event.t(), keyword()) :: :ok | :muted | :disabled | :dropped | {:error, term()}
  def forward(%Event{} = event, opts \\ []) do
    if muted?(event.fingerprint) do
      :telemetry.execute(@muted, %{count: 1}, %{source: event.source})
      :muted
    else
      dispatch_if_configured(event, opts)
    end
  end

  defp dispatch_if_configured(%Event{} = event, opts) do
    case Config.cloud_config() do
      :disabled ->
        :disabled

      {:ok, config} ->
        async? = Keyword.get(opts, :async, config.async)
        payload = Event.to_cloud_payload(event, config.project_id)

        if async? do
          dispatch_async(payload, config, event.source)
        else
          send_now(payload, config, event.source)
        end
    end
  end

  @doc "Sends a cloud error payload synchronously via `GoodissuesEx.create_error/2`."
  @spec send_now(map(), Config.cloud_config(), String.t()) :: :ok | {:error, term()}
  def send_now(payload, config, source \\ "server") do
    case GoodissuesEx.create_error(config.client, payload) do
      {:ok, _response} ->
        :ok

      {:error, reason} ->
        :telemetry.execute(@failed, %{count: 1}, %{source: source})

        Logger.warning(
          "GoodBase.Issues.CloudForwarder: create_error failed (#{inspect(reason, limit: 10, printable_limit: 200)})"
        )

        {:error, reason}
    end
  end

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    table = :ets.new(name, [:named_table, :public, :set, write_concurrency: true])
    :ets.insert(table, {:in_flight, 0})

    if name == __MODULE__ and Process.whereis(GoodBase.PubSub) != nil do
      _ = Phoenix.PubSub.subscribe(GoodBase.PubSub, @muted_topic)
    end

    reload_ms = Keyword.get(opts, :reload_interval_ms, @default_reload_ms)
    retry_ms = Keyword.get(opts, :retry_interval_ms, @default_retry_ms)

    state = %{
      name: name,
      table: table,
      reload_ms: reload_ms,
      retry_ms: retry_ms
    }

    if Keyword.get(opts, :load_muted, true) do
      schedule_reload(reload_muted(table), state)
    end

    {:ok, state}
  end

  @impl true
  def handle_info({:muted_changed, from, fingerprint, muted?}, state) do
    if from != node() do
      put_muted_ets(state.table, fingerprint, muted?)
    end

    {:noreply, state}
  end

  def handle_info(:reload_muted, state) do
    schedule_reload(reload_muted(state.table), state)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule_reload(:ok, %{reload_ms: ms}) when is_integer(ms) and ms > 0 do
    Process.send_after(self(), :reload_muted, ms)
  end

  defp schedule_reload(:error, %{retry_ms: ms}) when is_integer(ms) and ms > 0 do
    Process.send_after(self(), :reload_muted, ms)
  end

  defp schedule_reload(_status, _state), do: :ok

  defp put_muted_ets(table, fingerprint, true) do
    :ets.insert(table, {{:muted, fingerprint}, true})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp put_muted_ets(table, fingerprint, false) do
    :ets.delete(table, {:muted, fingerprint})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp dispatch_async(payload, config, source) do
    cond do
      Process.whereis(GoodBase.Issues.TaskSupervisor) == nil ->
        :telemetry.execute(@dropped, %{count: 1}, %{reason: :unavailable, source: source})
        :dropped

      reserve_slot(config.max_in_flight) == :full ->
        :telemetry.execute(@dropped, %{count: 1}, %{reason: :saturated, source: source})
        :dropped

      true ->
        start_task(payload, config, source)
    end
  end

  defp start_task(payload, config, source) do
    case Task.Supervisor.start_child(GoodBase.Issues.TaskSupervisor, fn ->
           try do
             send_now(payload, config, source)
           after
             release_slot()
           end
         end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        release_slot()
        {:error, reason}
    end
  end

  defp reserve_slot(max_in_flight) do
    count = :ets.update_counter(__MODULE__, :in_flight, {2, 1}, {:in_flight, 0})

    if count <= max_in_flight do
      :ok
    else
      release_slot()
      :full
    end
  rescue
    ArgumentError -> :full
  end

  defp release_slot do
    :ets.update_counter(__MODULE__, :in_flight, {2, -1, 0, 0}, {:in_flight, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end
end
