defmodule GoodBase.Runtime.Production.Incidents.Evidence do
  @moduledoc """
  Snapshot of a projected passive cut. All bounds are boot-local monotonic
  microseconds. A confirmed end is distinct from a lost follow-on interval.
  Sequence numbers are private until ranked within the observation.
  """
  alias GoodBase.Runtime.Production.{Fields, OperationDetail}
  alias GoodBase.Runtime.Production.Incidents.Rules

  @gaps ~w(startup eviction sampling attribution_loss collector_overflow node_loss clock_uncertainty source_absent incomplete_scan)a
  @sources [:complete, :partial, :unavailable, :unverified]

  @type source :: :complete | :partial | :unavailable | :unverified
  @type cut :: %{
          revision: binary(),
          events: [map()],
          from_us: integer(),
          through_us: integer(),
          ended?: boolean(),
          gaps: [atom()],
          db: source(),
          liveview: source()
        }

  @doc "Validates the entire cut before reducing or trimming any detail."
  @spec build(map(), map(), map(), map()) :: {:ok, map(), pos_integer()} | :invalid
  def build(ctx, rule, trigger, cut) do
    with true <- valid_window?(cut, trigger, ctx.limits),
         true <- Enum.all?(cut.events, &eligible?(&1, trigger, cut, ctx)),
         true <- trigger in cut.events,
         events = Enum.uniq(cut.events),
         true <- Enum.uniq_by(events, & &1.event_id) == events,
         true <- Enum.uniq_by(events, & &1.seq) == events do
      sorted = Enum.sort_by(events, & &1.seq)

      db = aggregate(sorted, cut.db)

      evidence = %{
        revision: cut.revision,
        duration_us: trigger[:duration_us],
        threshold_us: threshold(rule),
        db: db,
        coverage: coverage(cut, trigger, db)
      }

      samples =
        sorted
        |> Enum.with_index(1)
        |> Enum.sort_by(fn {e, rank} ->
          {e != trigger, abs(e.mono_us - trigger.mono_us), rank}
        end)
        |> Enum.take(ctx.limits.incident_events)
        |> Enum.map(&sample/1)

      limit = ctx.limits.incident_bytes
      fitted = fit(evidence, samples, length(events), limit)
      if Rules.captured?(ctx.policy, trigger), do: detail(fitted, trigger, limit), else: fitted
    else
      _ -> :invalid
    end
  rescue
    _ -> :invalid
  end

  defp valid_window?(
         %{
           events: events,
           revision: revision,
           from_us: low,
           through_us: high,
           ended?: ended,
           gaps: gaps,
           db: db,
           liveview: lv
         } = cut,
         t,
         limits
       )
       when map_size(cut) == 8 and is_boolean(ended) and
              db in @sources and lv in @sources and length(gaps) <= 16 and
              length(events) <= limits.account_events + 1 do
    Fields.id?(revision, "rev_") and Enum.all?(gaps, &(&1 in @gaps)) and
      interval?(low, high, t)
  end

  defp valid_window?(_, _, _), do: false

  defp interval?(low, high, t) do
    low in (t.mono_us - 10_000_000)..t.mono_us and high in t.mono_us..(t.mono_us + 5_000_000)
  end

  defp eligible?(t, t, _, _), do: true

  defp eligible?(e, t, cut, ctx) do
    Rules.child?(e, t) and e.mono_us in cut.from_us..cut.through_us and
      (is_nil(e[:shape]) or MapSet.member?(ctx.equality_accounts, t.account_id))
  end

  defp threshold(%{threshold_ms: ms}), do: ms * 1_000
  defp threshold(_), do: nil

  defp aggregate(events, status) do
    queries = Enum.filter(events, &(&1.kind == :db_query))
    times = for %{query_time_us: us} <- queries, is_integer(us), do: us
    shapes = for %{shape: id} <- queries, is_integer(id), do: id

    known = queries != [] or status == :complete

    %{
      observed_queries: if(known, do: length(queries)),
      timed_queries: if(known, do: length(times)),
      query_time_us: if(known and length(times) == length(queries), do: Enum.sum(times)),
      repeated: repeated(shapes, queries)
    }
  end

  defp repeated(shapes, queries) when shapes == [] or length(shapes) != length(queries), do: nil

  defp repeated(shapes, _) do
    shapes
    |> Enum.frequencies()
    |> Enum.filter(fn {_, n} -> n > 1 end)
    |> Enum.sort_by(fn {id, n} -> {-n, id} end)
    |> Enum.take(5)
    |> Enum.map(fn {id, n} -> %{shape: "q_#{id}", count: n} end)
  end

  defp coverage(cut, t, db) do
    gaps =
      cut.gaps
      |> gap(db.timed_queries != db.observed_queries, :missing_timing)
      |> gap(cut.db == :unavailable or cut.liveview == :unavailable, :source_absent)
      |> gap(cut.from_us > t.mono_us - 10_000_000, :missing_prehistory)
      |> gap(not cut.ended? and cut.through_us < t.mono_us + 5_000_000, :missing_follow_on)
      |> Enum.uniq()

    %{
      requested: [instant(t, -10_000_000), instant(t, 5_000_000)],
      observed: [instant(t, cut.from_us - t.mono_us), instant(t, cut.through_us - t.mono_us)],
      observation_end: cut.ended?,
      gaps: gaps,
      sources: %{db: cut.db, liveview: cut.liveview, trace: :disabled},
      complete: gaps == [] and cut.db == :complete and cut.liveview == :complete
    }
  end

  defp instant(t, offset),
    do: t.triggered_at |> DateTime.add(offset, :microsecond) |> DateTime.to_iso8601()

  defp gap(gaps, true, code), do: [code | gaps]
  defp gap(gaps, false, _), do: gaps

  defp sample({e, rank}) do
    event = %{
      event_id: e.event_id,
      seq: Integer.to_string(rank),
      phase: e.phase,
      at: DateTime.to_iso8601(e.triggered_at),
      duration_us: e[:duration_us],
      kind: if(e.kind == :db_query, do: "db.query", else: "lv.event")
    }

    {rank, if(e[:shape], do: Map.put(event, :shape, "q_#{e.shape}"), else: event)}
  end

  defp fit(base, samples, count, limit) do
    case encode(base, samples, count, limit) do
      :invalid -> search(base, samples, count, limit, 1, length(samples) - 1, :invalid)
      result -> result
    end
  end

  defp search(_, _, _, _, low, high, best) when low > high, do: best

  defp search(base, samples, count, limit, low, high, best) do
    mid = div(low + high, 2)

    case encode(base, Enum.take(samples, mid), count, limit) do
      :invalid -> search(base, samples, count, limit, low, mid - 1, best)
      result -> search(base, samples, count, limit, mid + 1, high, result)
    end
  end

  # Operation detail only uses spare bytes, so it never displaces the fitted evidence.
  # Its absence under prod-operation-v1 records the loss.
  defp detail({:ok, evidence, _} = fitted, trigger, limit) do
    with true <- OperationDetail.valid?(trigger.detail, trigger[:duration_us]),
         detailed = Map.put(evidence, :operation, trigger.detail),
         bytes when bytes <= limit <- byte_size(Jason.encode!(detailed)) do
      {:ok, detailed, bytes}
    else
      _ -> fitted
    end
  end

  defp detail(:invalid, _, _), do: :invalid

  defp encode(base, samples, count, limit) do
    omitted = count - length(samples)

    coverage =
      Map.merge(base.coverage, %{
        omitted: omitted,
        truncated: omitted > 0,
        complete: base.coverage.complete and omitted == 0,
        gaps: gap(base.coverage.gaps, omitted > 0, :event_limit)
      })

    detail = samples |> Enum.sort() |> Enum.map(&elem(&1, 1))
    evidence = Map.merge(base, %{coverage: coverage, events: detail})
    bytes = byte_size(Jason.encode!(evidence))
    if bytes <= limit, do: {:ok, evidence, bytes}, else: :invalid
  end
end
