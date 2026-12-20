defmodule GoodBase.Issues.LocalWriter do
  @moduledoc """
  Bounded asynchronous writer that persists normalized `GoodBase.Issues.Event`
  records into `issues_errors` and `issues_occurrences`.

  Admission is controlled by a public ETS counter so error storms drop excess
  events instead of growing an unbounded mailbox or saturating `GoodBase.Repo`.
  """
  use GenServer

  import Ecto.Query

  alias GoodBase.Issues.{Config, Error, Event, FailureRef, Occurrence}
  alias GoodBase.Repo

  @dropped [:goodbase_issues, :local, :dropped]
  @write_failed [:goodbase_issues, :local, :write_failed]

  @doc "Starts the local writer GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  @doc """
  Enqueues an event for local persistence if the writer is running and below
  capacity. Never blocks or raises.
  """
  @spec enqueue(Event.t(), atom()) :: :ok | {:error, :unavailable | :saturated}
  def enqueue(%Event{} = event, name \\ __MODULE__) when is_atom(name) do
    enqueue(event, name, nil)
  end

  @doc "Enqueues an event with an optional private failure digest."
  @spec enqueue(Event.t(), atom(), FailureRef.key() | nil) ::
          :ok | {:error, :unavailable | :saturated}
  def enqueue(%Event{} = event, name, failure_key) do
    case Process.whereis(name) do
      nil ->
        {:error, :unavailable}

      pid ->
        case admit(name, pid) do
          :ok ->
            send(pid, {:write, event, failure_key})
            :ok

          {:error, reason} ->
            emit_lost(@dropped, reason, event.source)
            {:error, reason}
        end
    end
  end

  @doc "Persists an event synchronously in a deduplicated transaction."
  @spec record_sync(Event.t()) :: {:ok, {Error.t(), Occurrence.t()}} | {:error, term()}
  def record_sync(%Event{} = event), do: record_sync(event, nil)

  defp record_sync(event, failure_key) do
    Repo.transaction(
      fn ->
        {error, occurrence} = record!(event)
        if failure_key, do: FailureRef.store(failure_key, occurrence)
        {error, occurrence}
      end,
      timeout: Config.write_timeout_ms(),
      log: false
    )
  end

  @doc "Locks the group and inserts one local occurrence in the caller's transaction."
  @spec record!(Event.t()) :: {Error.t(), Occurrence.t()}
  def record!(%Event{} = event) do
    true = Repo.in_transaction?()

    Repo.query!(
      "SELECT pg_advisory_xact_lock(hashtext($1))",
      [event.fingerprint],
      log: false,
      telemetry_event: nil
    )

    error = upsert_error!(event)
    {error, insert_occurrence!(error, event)}
  end

  @doc "Returns the number of admitted events waiting to be written."
  @spec pending(atom()) :: non_neg_integer()
  def pending(name \\ __MODULE__) when is_atom(name) do
    :ets.lookup_element(name, :admitted, 2)
  rescue
    ArgumentError -> 0
  end

  @doc "Waits until every event queued before this call has been processed."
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
    capacity = Keyword.get_lazy(opts, :capacity, &Config.local_capacity/0)

    table = :ets.new(name, [:named_table, :public, :set, write_concurrency: true])
    :ets.insert(table, [{:admitted, 0}, {:capacity, capacity}])
    Process.flag(:trap_exit, true)

    {:ok, %{name: name, table: table}}
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_info({:write, %Event{} = event, failure_key}, state) do
    try do
      case record_sync(event, failure_key) do
        {:ok, _result} -> :ok
        {:error, _reason} -> emit_lost(@write_failed, :error, event.source)
      end
    rescue
      _error -> emit_lost(@write_failed, :error, event.source)
    catch
      _kind, _reason -> emit_lost(@write_failed, :error, event.source)
    after
      :ets.update_counter(state.table, :admitted, -1)
    end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, _state) do
    drop_queued()
  end

  @impl true
  def format_status(status) do
    Map.merge(status, %{state: :redacted, message: :redacted, reason: :redacted, log: []})
  end

  defp upsert_error!(%Event{} = event) do
    now = event.occurred_at

    case Repo.one(from(e in Error, where: e.fingerprint == ^event.fingerprint),
           log: false,
           telemetry_event: nil
         ) do
      nil ->
        %Error{}
        |> Error.create_changeset(%{
          fingerprint: event.fingerprint,
          source: event.source,
          kind: event.kind,
          reason: event.reason,
          source_line: event.source_line,
          source_function: event.source_function,
          status: "unresolved",
          muted: false,
          occurrence_count: 1,
          first_occurrence_at: now,
          last_occurrence_at: now
        })
        |> Repo.insert!(log: false, telemetry_event: nil)

      %Error{} = existing ->
        next_status =
          if existing.status == "resolved" and not existing.muted,
            do: "unresolved",
            else: existing.status

        existing
        |> Ecto.Changeset.change(%{
          reason: event.reason,
          source_line: event.source_line,
          source_function: event.source_function,
          status: next_status,
          occurrence_count: existing.occurrence_count + 1,
          last_occurrence_at: now
        })
        |> Repo.update!(log: false, telemetry_event: nil)
    end
  end

  defp insert_occurrence!(%Error{id: error_id}, %Event{} = event) do
    %Occurrence{error_id: error_id}
    |> Occurrence.create_changeset(%{
      reason: event.reason,
      stacktrace: stringify_stacktrace(event.stacktrace),
      context: event.context,
      breadcrumbs: event.breadcrumbs,
      correlation_id: event.correlation_id,
      trace_id: event.trace_id,
      account_id: valid_uuid(event.account_id),
      user_id: valid_uuid(event.user_id),
      inserted_at: event.occurred_at
    })
    |> Repo.insert!(log: false, telemetry_event: nil)
  end

  defp stringify_stacktrace(%{lines: lines}) when is_list(lines) do
    %{"lines" => Enum.map(lines, &stringify_line/1)}
  end

  defp stringify_stacktrace(_other), do: %{"lines" => []}

  defp stringify_line(line) when is_map(line) do
    Map.new(line, fn {key, value} -> {to_string(key), value} end)
  end

  defp stringify_line(line) when is_binary(line), do: line
  defp stringify_line(line), do: inspect(line)

  defp valid_uuid(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp valid_uuid(_other), do: nil

  defp admit(table, owner_pid) do
    cond do
      :ets.info(table, :owner) != owner_pid ->
        {:error, :unavailable}

      :ets.update_counter(table, :admitted, 1) <= :ets.lookup_element(table, :capacity, 2) ->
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
      {:write, %Event{source: source}, _failure_key} ->
        emit_lost(@write_failed, :shutdown, source)
        drop_queued()
    after
      0 -> :ok
    end
  end

  defp emit_lost(event, reason, source) do
    :telemetry.execute(event, %{count: 1}, %{reason: reason, source: source})
    :ok
  end
end
