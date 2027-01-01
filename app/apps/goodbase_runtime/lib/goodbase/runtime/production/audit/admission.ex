defmodule GoodBase.Runtime.Production.Audit.Admission do
  @moduledoc "Fixed-memory ingress limits and isolated pre-dispatch denial accounting."

  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Audit.Event

  alias GoodBase.Runtime.Production.RateWindow

  @buckets 4096
  @operations [:nodes, :observations, :observation, :incidents, :incident, :operation_examples]
  @reasons [:unauthenticated, :forbidden, :invalid_request, :rate_limited, :store_unavailable]
  @samples for(op <- @operations, reason <- @reasons, do: {op, reason})
           |> Enum.with_index(1)
           |> Map.new()

  @doc "Install fresh per-node budgets before publishing a boot."
  @spec init() :: :ok
  def init do
    :persistent_term.put(
      __MODULE__,
      %{
        rates: :atomics.new(@buckets + 1, []),
        start: System.monotonic_time(:second),
        samples: :atomics.new(map_size(@samples), [])
      }
    )
  end

  @doc "Charge a hashed peer bucket and the entire node before authentication."
  @spec allow?(tuple()) :: boolean()
  def allow?(ip) do
    %{rates: rates, start: start} = :persistent_term.get(__MODULE__)
    second = System.monotonic_time(:second) - start

    RateWindow.take(rates, :erlang.phash2(ip, @buckets) + 1, second, 30) and
      RateWindow.take(rates, @buckets + 1, second, 100)
  end

  @doc "Count every rejection and retain one server-generated sample per operation, reason and UTC hour."
  @spec denied(atom(), integer(), boolean()) :: :ok
  def denied(operation, status, admitted?) do
    reason = reason(status)

    :telemetry.execute([:goodbase, :runtime, :ingress, :denied], %{count: 1}, %{
      operation: operation,
      reason: reason
    })

    if admitted? and sample?(operation, reason) do
      Repo.query!(
        """
        INSERT INTO runtime_ingress_denials(request_id, operation, reason)
        VALUES ($1, $2, $3) ON CONFLICT DO NOTHING
        """,
        [Event.request_id(), Atom.to_string(operation), Atom.to_string(reason)],
        log: false,
        telemetry_event: nil,
        timeout: 250
      )
    end

    :ok
  catch
    _, _ -> :ok
  end

  defp sample?(operation, reason) do
    %{samples: samples} = :persistent_term.get(__MODULE__)
    slot = Map.fetch!(@samples, {operation, reason})
    RateWindow.take(samples, slot, div(System.system_time(:second), 60), 1)
  end

  defp reason(401), do: :unauthenticated
  defp reason(403), do: :forbidden
  defp reason(429), do: :rate_limited
  defp reason(status) when status in 400..499, do: :invalid_request
  defp reason(_), do: :store_unavailable
end
