defmodule GoodBase.Webhooks.Inbound.ProcessJob do
  @moduledoc """
  Processes accepted inbound webhook events (`%{"ids" => [id]}`), or manual
  replays (`%{"ids" => [id], "manual" => true}`).

  For each event: acquires a 60-second lease, resolves the configured handler,
  invokes `handler.handle_event/1` inside a rescue/catch wrapper, records an
  `Inbound.Attempt`, and updates the event in one transaction:

    * `:ok` - `processed`
    * `:ignore` - `ignored`
    * `{:error, :permanent, reason}` - `failed` immediately, no retries
    * `{:error, reason}` or raised exception - retries with `Schedule` backoff
      up to attempt 8, then marks `failed`

  Manual replays do not increment `attempt_count` and do not schedule retries
  on failure.
  """
  use PgFlow.Job
  use GoodBase.PgFlow.PluginGroup

  import Ecto.Query

  require Logger

  alias GoodBase.Repo
  alias GoodBase.Webhooks.Inbound.{Attempt, Authority, Catalog, Event}
  alias GoodBase.Webhooks.{Plugin, Schedule}

  @job queue: :webhook_inbound_process, max_attempts: 3, base_delay: 10, timeout: 120

  @lease_seconds 60
  @max_error_bytes 4_000

  perform do
    Plugin.handler(&__MODULE__.execute_authorized/2, &execute(:job, &1, &2))
  end

  defp execute(:job, input, _context), do: run(input)

  @doc "Processes `input`'s inbound events. Returns outcome counts."
  @spec run(map()) :: map()
  def run(%{"ids" => ids} = input) when is_list(ids) do
    manual? = Map.get(input, "manual", false) == true

    ids
    |> Enum.map(&process(&1, manual?))
    |> Enum.frequencies()
    |> Map.new(fn {outcome, n} -> {Atom.to_string(outcome), n} end)
  end

  defp process(id, manual?) do
    now = DateTime.utc_now()

    case lease(id, manual?, now) do
      nil ->
        :skipped

      %Event{} = event ->
        Logger.metadata(request_id: event.id)
        execute_event(Event.with_decoded_payload(event), manual?, now)
    end
  end

  defp lease(id, manual?, now) do
    query =
      from e in Event,
        where: e.id == ^id,
        where: is_nil(e.lease_until) or e.lease_until < ^now,
        select: e

    query =
      if manual?,
        do: query,
        else: where(query, [e], e.status == :pending and e.next_attempt_at <= ^now)

    case Repo.update_all(query, set: [lease_until: DateTime.add(now, @lease_seconds)]) do
      {1, [event]} -> event
      {0, []} -> nil
    end
  end

  defp execute_event(event, manual?, now) do
    started = System.monotonic_time(:millisecond)
    result = dispatch(event, manual?, now, started)
    duration_ms = elapsed(started)
    report(result, event, manual?, duration_ms)
  end

  defp elapsed(started), do: max(System.monotonic_time(:millisecond) - started, 0)

  defp dispatch(%Event{plugin_id: nil} = event, manual?, now, started) do
    result =
      case Catalog.descriptor(event.handler) do
        {:ok, %{owner: {:plugin, _, _}}} -> {:error, :permanent, :stale_binding}
        _ -> invoke_handler(event)
      end

    finish(result, event, manual?, now, started)
  end

  defp dispatch(event, manual?, now, started) do
    case local_transaction(event, manual?, now, started) do
      {:ok, outcome} ->
        outcome

      {:error, :lost_lease} ->
        :skipped

      {:error, :stale_binding} ->
        finish({:error, :permanent, :stale_binding}, event, manual?, now, started)

      {:error, :permanent} ->
        finish({:error, :permanent, :handler_failed}, event, manual?, now, started)

      {:error, :handler_failed} ->
        finish({:error, :handler_failed}, event, manual?, now, started)

      {:error, _} ->
        finish({:error, :unavailable}, event, manual?, now, started)
    end
  end

  defp local_transaction(event, manual?, now, started) do
    {:ok, result} =
      Repo.transaction(fn ->
        with :ok <- Authority.check(event),
             :ok <- lock_lease(event) do
          apply_handler(event, manual?, now, started)
        end
      end)

    result
  catch
    _, _ -> {:error, :unavailable}
  end

  # The package already holds the installation lock in an outer transaction.
  # Isolate handler writes so a rejection can still commit its retry record.
  defp apply_handler(event, manual?, now, started) do
    Repo.query!("SAVEPOINT inbound_handler")

    result =
      case invoke_handler(event) do
        result when result in [:ok, :ignore] ->
          {:ok, persist(classify(result, event, manual?), event, manual?, now, started)}

        {:error, :permanent, _} ->
          {:error, :permanent}

        _ ->
          {:error, :handler_failed}
      end

    if match?({:error, _}, result), do: Repo.query!("ROLLBACK TO SAVEPOINT inbound_handler")
    Repo.query!("RELEASE SAVEPOINT inbound_handler")
    result
  end

  defp lock_lease(event) do
    leased =
      from e in Event,
        where: e.id == ^event.id and e.lease_until == ^event.lease_until,
        select: e.id,
        lock: "FOR UPDATE"

    if Repo.one(leased), do: :ok, else: {:error, :lost_lease}
  end

  defp finish(result, event, manual?, now, started) do
    {:ok, outcome} =
      Repo.transaction(fn ->
        case lock_lease(event) do
          :ok -> persist(classify(result, event, manual?), event, manual?, now, started)
          {:error, :lost_lease} -> :skipped
        end
      end)

    outcome
  end

  defp persist(outcome, event, manual?, now, started) do
    Repo.insert!(%Attempt{
      event_id: event.id,
      attempted_at: now,
      manual: manual?,
      outcome: attempt_outcome(outcome),
      duration_ms: elapsed(started),
      error: outcome_error(outcome)
    })

    record(outcome, event, manual?, now)
    outcome
  end

  defp report(:skipped, _, _, _), do: :skipped

  defp report(outcome, event, manual?, duration_ms) do
    telemetry_outcome = telemetry_outcome(outcome)

    :telemetry.execute(
      [:goodbase_webhooks, :inbound, :attempt, :stop],
      %{duration: duration_ms},
      %{
        account_id: event.account_id,
        endpoint_id: event.endpoint_id,
        event_id: event.id,
        handler: event.handler,
        event_type: event.event_type,
        outcome: telemetry_outcome,
        reason: telemetry_reason(outcome_error(outcome)),
        manual: manual?
      }
    )

    telemetry_outcome
  end

  defp telemetry_reason(":stale_binding"), do: :stale_binding
  defp telemetry_reason(":unavailable"), do: :unavailable
  defp telemetry_reason(nil), do: nil
  defp telemetry_reason(_), do: :handler_failed

  defp invoke_handler(%Event{handler: key} = event) do
    target_scope = if is_nil(event.account_id), do: :installation, else: :account

    case Catalog.fetch_for_scope(key, target_scope) do
      {:error, :unknown} ->
        {:error, :permanent, "unknown handler #{inspect(key)}"}

      {:error, :ineligible} ->
        {:error, :permanent, "handler #{inspect(key)} is not eligible for #{target_scope} events"}

      {:ok, handler} ->
        try do
          handler.handle_event(event)
        rescue
          exception ->
            {:error, Exception.format(:error, exception, __STACKTRACE__)}
        catch
          kind, reason ->
            {:error, Exception.format(kind, reason, __STACKTRACE__)}
        end
    end
  end

  defp classify(:ok, _event, _manual?), do: :processed
  defp classify(:ignore, _event, _manual?), do: :ignored

  defp classify({:error, :permanent, reason}, _event, _manual?),
    do: {:failed, format_error(reason)}

  defp classify({:error, reason}, _event, true), do: {:manual_failed, format_error(reason)}

  defp classify({:error, reason}, event, false) do
    message = format_error(reason)

    case Schedule.next_delay(event.attempt_count + 1, nil) do
      {:retry, seconds} -> {:retry, seconds, message}
      :give_up -> {:failed, message}
    end
  end

  defp classify(other, event, manual?),
    do: classify({:error, "unexpected handler return: #{inspect(other)}"}, event, manual?)

  defp attempt_outcome(:processed), do: :processed
  defp attempt_outcome(:ignored), do: :ignored
  defp attempt_outcome({:retry, _seconds, _err}), do: :failed
  defp attempt_outcome({:failed, _err}), do: :failed
  defp attempt_outcome({:manual_failed, _err}), do: :failed

  defp outcome_error(:processed), do: nil
  defp outcome_error(:ignored), do: nil
  defp outcome_error({:retry, _seconds, err}), do: err
  defp outcome_error({:failed, err}), do: err
  defp outcome_error({:manual_failed, err}), do: err

  defp telemetry_outcome(:processed), do: :processed
  defp telemetry_outcome(:ignored), do: :ignored
  defp telemetry_outcome({:retry, _seconds, _err}), do: :retrying
  defp telemetry_outcome({:failed, _err}), do: :failed
  defp telemetry_outcome({:manual_failed, _err}), do: :failed

  defp record(:processed, event, manual?, now) do
    update_event(event, manual?,
      status: :processed,
      processed_at: now,
      next_attempt_at: nil,
      last_error: nil
    )
  end

  defp record(:ignored, event, manual?, now) do
    update_event(event, manual?,
      status: :ignored,
      processed_at: now,
      next_attempt_at: nil,
      last_error: nil
    )
  end

  defp record({:failed, error}, event, manual?, _now) do
    update_event(event, manual?,
      status: :failed,
      next_attempt_at: nil,
      last_error: error
    )
  end

  defp record({:manual_failed, error}, event, true, _now) do
    update_event(event, true, last_error: error)
  end

  defp record({:retry, seconds, error}, event, false, now) do
    at = DateTime.add(now, seconds)

    update_event(event, false,
      status: :pending,
      next_attempt_at: at,
      last_error: error
    )

    case PgFlow.enqueue_at(__MODULE__, %{"ids" => [event.id]}, at) do
      {:ok, _run_id} ->
        :ok

      {:error, reason} ->
        Logger.warning("inbound webhook retry not enqueued: #{inspect(reason)}")
    end
  end

  defp update_event(event, manual?, changes) do
    set = [set: [{:lease_until, nil}, {:updated_at, DateTime.utc_now()} | changes]]
    updates = if manual?, do: set, else: set ++ [inc: [attempt_count: 1]]
    Repo.update_all(from(e in Event, where: e.id == ^event.id), updates)
  end

  defp format_error(reason) when is_binary(reason), do: truncate(reason)
  defp format_error(reason), do: reason |> inspect() |> truncate()

  defp truncate(str) when byte_size(str) <= @max_error_bytes, do: str
  defp truncate(str), do: binary_part(str, 0, @max_error_bytes)
end
