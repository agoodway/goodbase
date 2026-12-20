defmodule GoodBase.Hooks.Events do
  @moduledoc "Stages one immutable envelope and resolves pinned delivery targets."
  alias GoodBase.Hooks.{Error, Event, Runtime, Schema, Selection, Target}
  @audience %Target{owner: :audience, handler_id: "internal.account", mode: :live}

  @doc "Stages selected routes in the caller transaction."
  def stage(rt, ctx, d, data, work) do
    targets = Enum.map(work, &elem(&1, 1))
    targets = if d.observation == :account, do: [@audience | targets], else: targets

    with :ok <- verify(rt, work),
         targets when targets != [] <- targets do
      event = %Event{
        id: Ecto.UUID.generate(),
        key: d.key,
        version: d.version,
        account_id: ctx.account_id,
        correlation_id: ctx.correlation_id,
        occurred_at: DateTime.utc_now(),
        data: data
      }

      {m, s} = rt.delivery

      case m.stage(event, targets, s) do
        :ok -> :ok
        {:error, reason} -> {:error, %Error{key: d.key, code: :staging_failed, reason: reason}}
        _ -> {:error, %Error{key: d.key, code: :staging_failed}}
      end
    else
      [] -> :ok
      error -> error
    end
  end

  @doc "A retired address is terminal. Lookup errors remain retryable."
  def deliver(rt, %Event{} = event, %Target{} = target) do
    with true <- Schema.exact?(event, %Event{}) and Schema.exact?(target, %Target{}),
         %{kind: :emit} = d <- rt.catalog.definitions[event.key],
         true <- valid?(event, d) do
      invoke(rt, d, event, target)
    else
      _ -> {:error, :stale_binding}
    end
  end

  def deliver(_, _, _), do: {:error, :stale_binding}

  defp valid?(e, d) do
    e.version === d.version and Schema.uuid?(e.id) and Schema.uuid?(e.account_id) and
      (is_nil(e.correlation_id) or
         (is_binary(e.correlation_id) and String.valid?(e.correlation_id))) and
      utc?(e.occurred_at) and Schema.valid?(e.data, d.input)
  end

  defp utc?(
         %DateTime{
           calendar: Calendar.ISO,
           time_zone: "Etc/UTC",
           zone_abbr: "UTC",
           utc_offset: 0,
           std_offset: 0,
           year: y,
           month: m,
           day: d,
           hour: h,
           minute: min,
           second: s,
           microsecond: {us, precision}
         } = timestamp
       ) do
    Enum.all?([y, m, d, h, min, s, us, precision], &is_integer/1) and
      Calendar.ISO.valid_date?(y, m, d) and Calendar.ISO.valid_time?(h, min, s, {us, precision}) and
      map_size(timestamp) == map_size(struct(DateTime))
  end

  defp utc?(_), do: false

  defp invoke(_, %{observation: :account}, _, @audience), do: :ok

  defp invoke(rt, d, event, target) do
    with {h, _} = pair <- Selection.restore(rt, d, event.account_id, target),
         :ok <- Selection.current?(rt, pair) do
      case Runtime.handle(rt, h.callback, event, target) do
        :ok -> :ok
        {:error, reason} -> {:error, {:observer_failed, reason}}
        _ -> {:error, :invalid_return}
      end
    else
      nil -> {:error, :stale_binding}
      {:error, %Error{code: code}} -> {:error, code}
    end
  end

  defp verify(rt, work),
    do:
      Enum.reduce_while(work, :ok, fn pair, _ ->
        case Selection.current?(rt, pair) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
end
