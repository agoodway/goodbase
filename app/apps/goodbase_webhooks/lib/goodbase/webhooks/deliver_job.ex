defmodule GoodBase.Webhooks.DeliverJob do
  @moduledoc """
  Delivers webhook deliveries (`%{"ids" => [id]}`), enqueued by
  `GoodBase.Webhooks.emit/4` in the caller's transaction, so it only runs
  once they have committed. A redelivery is `%{"ids" => [id], "manual" =>
  true}`. The logic is `run/1` (PgFlow is not started in test, so tests call
  it directly).

  For each delivery: take a 60-second lease (skip it when another run holds
  one, or when it is not due), send it unless its endpoint is disabled, then
  record the attempt and the outcome in one transaction:

    * 2xx: succeeded; the endpoint is no longer failing.
    * 410: failed, and the endpoint is disabled as `:gone`.
    * anything else: the next attempt is scheduled with
      `PgFlow.enqueue_at/3` (`GoodBase.Webhooks.Schedule`), or the delivery
      fails after the eighth. An endpoint failing for 5 days is disabled.

  A manual attempt does not count toward the eight, and a failed one
  schedules nothing. Delivery outcomes never raise: PgFlow's own retries
  only cover a crash.
  """
  use PgFlow.Job
  use GoodBase.PgFlow.PluginGroup

  import Ecto.Query

  require Logger

  alias GoodBase.Repo
  alias GoodBase.Webhooks
  alias GoodBase.Webhooks.{Attempt, Delivery, Endpoint, Plugin, Schedule, Sender}

  @job queue: :webhook_deliver, max_attempts: 3, base_delay: 10, timeout: 120

  @lease_seconds 60
  @failing_limit_seconds 5 * 24 * 3600

  perform do
    Plugin.handler(&__MODULE__.execute_authorized/2, &execute(:job, &1, &2))
  end

  defp execute(:job, input, _context), do: run(input)

  @doc "Delivers `input`'s deliveries. Returns outcome counts."
  @spec run(map()) :: map()
  def run(%{"ids" => ids} = input) when is_list(ids) do
    manual? = Map.get(input, "manual", false) == true

    ids
    |> Enum.map(&deliver(&1, manual?))
    |> Enum.frequencies()
    |> Map.new(fn {outcome, n} -> {Atom.to_string(outcome), n} end)
  end

  defp deliver(id, manual?) do
    now = DateTime.utc_now()

    case lease(id, manual?, now) do
      nil ->
        :skipped

      %Delivery{} = delivery ->
        delivery = Repo.preload(delivery, [:endpoint, :event])
        Logger.metadata(request_id: delivery.event_id)

        if delivery.endpoint.enabled do
          attempt(delivery, manual?, now)
        else
          release(delivery)
          :endpoint_disabled
        end
    end
  end

  defp lease(id, manual?, now) do
    query =
      from d in Delivery,
        where: d.id == ^id,
        where: is_nil(d.lease_until) or d.lease_until < ^now,
        select: d

    query =
      if manual?,
        do: query,
        else: where(query, [d], d.status == :pending and d.next_attempt_at <= ^now)

    case Repo.update_all(query, set: [lease_until: DateTime.add(now, @lease_seconds)]) do
      {1, [delivery]} -> delivery
      {0, []} -> nil
    end
  end

  defp release(delivery) do
    Repo.update_all(from(d in Delivery, where: d.id == ^delivery.id), set: [lease_until: nil])
  end

  defp attempt(delivery, manual?, now) do
    result = Sender.send(delivery.endpoint, delivery.event, now)
    outcome = outcome(result, delivery, manual?)

    {:ok, outcome} =
      Repo.transaction(fn ->
        Repo.insert!(%Attempt{
          delivery_id: delivery.id,
          attempted_at: now,
          manual: manual?,
          status_code: result.status_code,
          duration_ms: result.duration_ms,
          error: result.error,
          response_body: result.response_body
        })

        record(outcome, delivery, result, manual?, now)
      end)

    :telemetry.execute(
      [:goodbase_webhooks, :webhooks, :attempt, :stop],
      %{duration: result.duration_ms},
      %{
        account_id: delivery.account_id,
        endpoint_id: delivery.endpoint_id,
        delivery_id: delivery.id,
        event_type: delivery.event.type,
        status_code: result.status_code,
        outcome: telemetry_outcome(outcome, result),
        manual: manual?
      }
    )

    outcome_name(outcome)
  end

  defp outcome(%{status_code: code}, _delivery, _manual?) when code in 200..299, do: :succeeded
  defp outcome(%{status_code: 410}, _delivery, _manual?), do: :gone
  defp outcome(_result, _delivery, true), do: :manual_failed

  defp outcome(result, delivery, false) do
    case Schedule.next_delay(delivery.attempt_count + 1, result.retry_after) do
      {:retry, seconds} -> {:retry, seconds}
      :give_up -> :failed
    end
  end

  defp record(:succeeded, delivery, result, manual?, now) do
    update_delivery(delivery, manual?,
      status: :succeeded,
      delivered_at: now,
      next_attempt_at: nil,
      last_status_code: result.status_code
    )

    Repo.update_all(from(e in Endpoint, where: e.id == ^delivery.endpoint_id),
      set: [failing_since: nil]
    )

    :succeeded
  end

  defp record(:gone, delivery, result, manual?, now) do
    update_delivery(delivery, manual?,
      status: :failed,
      next_attempt_at: nil,
      last_status_code: result.status_code
    )

    Webhooks.put_disabled(delivery.endpoint, :gone, now)
    :gone
  end

  defp record(:manual_failed, delivery, result, true, now) do
    update_delivery(delivery, true, last_status_code: result.status_code)
    mark_failing(delivery.endpoint, now)
    :manual_failed
  end

  defp record(:failed, delivery, result, false, now) do
    update_delivery(delivery, false,
      status: :failed,
      next_attempt_at: nil,
      last_status_code: result.status_code
    )

    mark_failing(delivery.endpoint, now)
    :failed
  end

  defp record({:retry, seconds}, delivery, result, false, now) do
    at = DateTime.add(now, seconds)

    update_delivery(delivery, false, next_attempt_at: at, last_status_code: result.status_code)

    case PgFlow.enqueue_at(__MODULE__, %{"ids" => [delivery.id]}, at) do
      {:ok, _run_id} -> :ok
      # The sweep picks the delivery up once it is due.
      {:error, reason} -> Logger.warning("webhook retry not enqueued: #{inspect(reason)}")
    end

    mark_failing(delivery.endpoint, now)
    {:retry, seconds}
  end

  defp update_delivery(delivery, manual?, changes) do
    set = [set: [{:lease_until, nil}, {:updated_at, DateTime.utc_now()} | changes]]
    updates = if manual?, do: set, else: set ++ [inc: [attempt_count: 1]]

    Repo.update_all(from(d in Delivery, where: d.id == ^delivery.id), updates)
  end

  # Starts the failing clock, or disables an endpoint that has been failing
  # for 5 days.
  defp mark_failing(%Endpoint{failing_since: nil} = endpoint, now) do
    Repo.update_all(from(e in Endpoint, where: e.id == ^endpoint.id and is_nil(e.failing_since)),
      set: [failing_since: now]
    )
  end

  defp mark_failing(%Endpoint{failing_since: since} = endpoint, now) do
    if DateTime.diff(now, since) >= @failing_limit_seconds,
      do: Webhooks.put_disabled(endpoint, :failing, now)
  end

  defp outcome_name({:retry, _seconds}), do: :retrying
  defp outcome_name(:manual_failed), do: :failed
  defp outcome_name(outcome), do: outcome

  defp telemetry_outcome(_outcome, %{error: "address_not_allowed"}), do: :refused
  defp telemetry_outcome(outcome, _result), do: outcome_name(outcome)
end
