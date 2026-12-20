defmodule GoodBase.DebugLog.Writer do
  @moduledoc """
  The debug log's single writer and its telemetry subscriptions.

  On start it creates an admission counter (a public ETS table named after
  the writer and owned by it) and attaches one telemetry handler per event of
  each registered handler module, replacing any stale attachment with the
  same id. `sync/1` attaches whatever was registered since. It detaches
  everything when it stops.

  The telemetry callback, `handle_event/4`, runs in the process that emitted
  the event. It builds the entry (`GoodBase.DebugLog.Submission`), reserves
  one of `:capacity` slots with an atomic counter update and sends the entry
  here. It never blocks and never raises, because telemetry detaches a
  handler that raises. The writer inserts one entry per message with a
  bounded timeout and then releases the slot.

  The debug log is not a journal. An entry that cannot be taken is lost and
  counted, never queued without bound:

    * `[:goodbase, :debug_log, :dropped]` before admission, with reason
      `:saturated`, `:too_large`, `:invalid`, `:unavailable` or the handler's
      own code
    * `[:goodbase, :debug_log, :write_failed]` after it, with reason `:error`
      or `:shutdown`

  Both carry the measurement `%{count: 1}` and the metadata
  `%{reason: atom, event: stored_name}`.
  """
  use GenServer

  alias GoodBase.DebugLog
  alias GoodBase.DebugLog.{Entry, Registry, Settings, Submission}
  alias GoodBase.Repo

  @dropped [:goodbase, :debug_log, :dropped]
  @write_failed [:goodbase, :debug_log, :write_failed]

  @doc """
  Starts the writer.

  ## Options

    * `:name` - the registered name, also the name of the admission table
      (default `GoodBase.DebugLog.Writer`)
    * `:capacity` - how many entries may wait to be written (default: the
      `:capacity` setting)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  @doc """
  Attaches a telemetry handler for every registered event that has none yet.

  Returns `:ok` also when no writer is running.
  """
  @spec sync(atom()) :: :ok
  def sync(name \\ __MODULE__) when is_atom(name) do
    GenServer.call(name, :sync)
  catch
    :exit, _reason -> :ok
  end

  @doc "How many admitted entries the writer has not finished writing."
  @spec pending(atom()) :: non_neg_integer()
  def pending(name \\ __MODULE__) when is_atom(name) do
    :ets.lookup_element(name, :admitted, 2)
  rescue
    ArgumentError -> 0
  end

  @doc """
  Waits until the writer has handled every entry sent to it before this call.

  Returns `{:error, :timeout}` if that takes longer than `timeout_ms`, and
  `:ok` when no writer is running.
  """
  @spec flush(atom(), non_neg_integer()) :: :ok | {:error, :timeout}
  def flush(name \\ __MODULE__, timeout_ms \\ 5_000) when is_atom(name) do
    GenServer.call(name, :flush, timeout_ms)
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
    :exit, _reason -> :ok
  end

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    capacity = Keyword.get_lazy(opts, :capacity, fn -> Settings.get(:capacity) end)

    table = :ets.new(name, [:named_table, :public, :set, write_concurrency: true])
    :ets.insert(table, {:admitted, 0})
    Process.flag(:trap_exit, true)

    state = %{
      name: name,
      table: table,
      config: %{writer: self(), table: table, capacity: capacity},
      attached: []
    }

    {:ok, attach(state)}
  end

  @impl true
  def handle_call(:sync, _from, state), do: {:reply, :ok, attach(state)}
  def handle_call(:flush, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_info({:write, attrs}, state) do
    try do
      write(attrs)
    rescue
      _error -> lost(@write_failed, :error, attrs.event)
    catch
      _kind, _reason -> lost(@write_failed, :error, attrs.event)
    after
      :ets.update_counter(state.table, :admitted, -1)
    end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.attached, &:telemetry.detach/1)
    drop_queued()
  end

  # Queued entries hold event payloads; keep them out of status and crash reports.
  @impl true
  def format_status(status) do
    Map.merge(status, %{state: :redacted, message: :redacted, reason: :redacted, log: []})
  end

  @doc """
  The telemetry callback. Runs in the emitting process and always returns `:ok`.
  """
  @spec handle_event(:telemetry.event_name(), map(), map(), map()) :: :ok
  def handle_event(event, measurements, metadata, config) do
    with {:ok, attrs} <- Submission.build(config.handler, event, measurements, metadata),
         :ok <- admit(config) do
      send(config.writer, {:write, attrs})
      :ok
    else
      :ignore -> :ok
      {:error, reason} -> lost(@dropped, reason, DebugLog.event_name(event))
    end
  rescue
    _error -> lost_safely(event)
  catch
    _kind, _reason -> lost_safely(event)
  end

  defp attach(state) do
    wanted =
      for handler <- Registry.handlers(), event <- handler.events() do
        {DebugLog, state.name, handler, event}
      end

    added = Enum.uniq(wanted) -- state.attached

    Enum.each(added, fn {DebugLog, _name, handler, event} = id ->
      # A previous writer that was killed never detached; replace its handler.
      _ = :telemetry.detach(id)

      :ok =
        :telemetry.attach(
          id,
          event,
          &__MODULE__.handle_event/4,
          Map.put(state.config, :handler, handler)
        )
    end)

    %{state | attached: state.attached ++ added}
  end

  defp write(attrs) do
    entry = struct!(Entry, Map.put(attrs, :inserted_at, DateTime.utc_now()))

    case Repo.insert(entry,
           timeout: Settings.get(:timeout_ms),
           log: false,
           telemetry_event: nil
         ) do
      {:ok, _entry} -> :ok
      {:error, _changeset} -> lost(@write_failed, :error, attrs.event)
    end
  end

  # One atomic increment decides admission, so concurrent emitters never
  # exceed capacity. A table owned by another process belongs to a writer
  # that has since restarted; this handler is stale.
  defp admit(%{table: table, capacity: capacity, writer: writer}) do
    cond do
      :ets.info(table, :owner) != writer ->
        {:error, :unavailable}

      :ets.update_counter(table, :admitted, 1) <= capacity ->
        :ok

      true ->
        :ets.update_counter(table, :admitted, -1)
        {:error, :saturated}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp drop_queued do
    receive do
      {:write, attrs} ->
        lost(@write_failed, :shutdown, attrs.event)
        drop_queued()
    after
      0 -> :ok
    end
  end

  defp lost(event, reason, name) do
    :telemetry.execute(event, %{count: 1}, %{reason: reason, event: name})
    :ok
  end

  defp lost_safely(event) do
    lost(@dropped, :invalid, DebugLog.event_name(event))
  rescue
    _error -> :ok
  end
end
