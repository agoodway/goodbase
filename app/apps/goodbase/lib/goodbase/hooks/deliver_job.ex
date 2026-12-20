defmodule GoodBase.Hooks.DeliverJob do
  @moduledoc "Executes one pinned observer. Only bounded decisions cross the worker boundary."
  use PgFlow.Job
  alias GoodBase.Hooks
  alias GoodBase.Hooks.{DeliveryAdapter, DeliveryCounts, Signals}
  alias GoodBase.PgFlow.Telemetry

  @job queue: :hooks_deliver, max_attempts: 8, base_delay: 30, timeout: 60

  perform do
    fn input, ctx -> Telemetry.perform(__MODULE__, ctx, fn -> run(input, ctx) end) end
  end

  @doc "Trusted metadata for the current synchronous observer invocation."
  @spec execution() :: map() | nil
  def execution, do: Process.get(__MODULE__)

  @doc "Runs one attempt against the admitted snapshot."
  @spec run(map(), map()) :: map()
  def run(input, ctx), do: run(input, ctx, Hooks.runtime())

  @doc "Runs one attempt against a supplied runtime."
  def run(input, ctx, rt) do
    start = System.monotonic_time()

    case Signals.decode(rt, input) do
      {:ok, e, t} ->
        outcome = attempt(rt, e, t, ctx)
        DeliveryCounts.record(t, outcome)

        DeliveryAdapter.report(:attempt, e.key, outcome, start, %{
          attempt: ctx.attempt,
          age:
            System.convert_time_unit(
              DateTime.diff(DateTime.utc_now(), e.occurred_at, :microsecond),
              :microsecond,
              :native
            )
        })

        result(outcome)

      {:plugin_unavailable, e, t} ->
        outcome = unavailable_plugin_outcome(rt.activation, e, t)
        DeliveryCounts.record(t, outcome)
        DeliveryAdapter.report(:attempt, e.key, outcome, start, %{attempt: ctx.attempt})
        result(outcome)

      :invalid ->
        DeliveryAdapter.report(:attempt, :unknown, :invalid, start)
        result(:invalid)
    end
  end

  defp unavailable_plugin_outcome(nil, _, _), do: :retry

  defp unavailable_plugin_outcome({mod, state}, e, t) do
    case mod.current?(t.binding, {e.key, t.owner, t.handler_id}, state) do
      false -> :stale
      _ -> :retry
    end
  catch
    _, _ -> :retry
  end

  defp attempt(rt, e, t, ctx) do
    previous = execution()

    try do
      Process.put(__MODULE__, %{
        event_id: e.id,
        effect_key: Signals.effect_key(e, t),
        run_id: ctx.run_id,
        attempt: ctx.attempt
      })

      decision(DeliveryAdapter.invoke(rt, e, t))
    catch
      _, _ -> :retry
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end

  defp decision(:ok), do: :ok
  defp decision({:error, code}) when code in [:stale_binding, :unauthorized], do: :stale
  defp decision({:error, :retired}), do: :retired
  defp decision({:error, {:observer_failed, :duplicate}}), do: :duplicate

  defp decision({:error, {:observer_failed, {:reject, code}}})
       when code in [:invalid, :forbidden, :retired], do: code

  defp decision(_), do: :retry

  defp result(:retry), do: raise("hook delivery failed")
  defp result(:stale), do: %{"outcome" => "skipped", "reason" => "stale"}
  defp result(code) when code in [:ok, :duplicate], do: %{"outcome" => Atom.to_string(code)}
  defp result(code), do: %{"outcome" => "rejected", "reason" => Atom.to_string(code)}
end
