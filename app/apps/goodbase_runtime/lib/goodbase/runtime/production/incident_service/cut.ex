defmodule GoodBase.Runtime.Production.IncidentService.Cut do
  @moduledoc "Join the pre-grace snapshot with a confirmed passive seal under fresh system authority."

  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Access.Collection
  alias GoodBase.Runtime.Production.EventBuffer.Capture

  @doc "Acquire only the subscribed terminal's root, rechecking the pin under lock."
  @spec acquire(map(), reference(), map()) :: {:ok, map()} | {:error, atom()}
  def acquire(state, ticket, terminal) do
    ctx = state.ctx
    binding = Capture.trigger(ctx.policy, terminal)

    Repo.transact(
      fn ->
        with {:ok, grant} <- Collection.capture(ctx.policy, binding, ctx.sources) do
          Capture.request(state.buffer, {:cut, ticket, grant})
        end
      end,
      log: false,
      telemetry_event: nil,
      timeout: 1500
    )
  catch
    _, _ -> {:error, :store_unavailable}
  end

  @doc "Keep the committed trigger even if the ring evicted it during admission or grace."
  @spec build(map(), map(), map() | nil, pos_integer()) :: map()
  def build(t, snapshot, earlier, limit) do
    previous = earlier || %{events: [], start: snapshot.start}
    low = max(min(previous.start, snapshot.start), t.mono_us - 10_000_000)

    children =
      (previous.events ++ snapshot.events)
      |> Enum.uniq_by(& &1["event_id"])
      |> Enum.filter(
        &(&1["event_id"] != t.event_id and &1["mono_us"] in low..(t.mono_us + 5_000_000))
      )
      |> Enum.sort_by(&abs(&1["mono_us"] - t.mono_us))

    events = [t | Enum.map(Enum.take(children, limit), &child(&1, t))]
    losses = snapshot.losses

    gaps =
      for {true, reason} <- [
            {snapshot.removed > 0, :eviction},
            {losses.pending + losses.dropped > 0, :collector_overflow},
            {length(children) > limit, :incomplete_scan}
          ],
          do: reason

    %{
      events: events,
      revision: snapshot.revision,
      from_us: low,
      through_us: Enum.max_by(events, & &1.mono_us).mono_us,
      ended?: true,
      gaps: gaps,
      db: :unverified,
      liveview: :unverified
    }
  end

  defp child(row, t) do
    {:ok, at, 0} = DateTime.from_iso8601(row["at"])

    common =
      t
      |> Map.take(~w(deployment account_id runtime_id epoch root_id observation_id release_id)a)
      |> Map.merge(%{
        event_id: row["event_id"],
        seq: String.to_integer(row["seq"]),
        triggered_at: at,
        mono_us: row["mono_us"],
        duration_us: row["duration_us"]
      })

    case row["kind"] do
      "db.query" ->
        Map.merge(common, %{
          kind: :db_query,
          phase: :point,
          query_time_us: row["attrs"]["query_us"]
        })

      _ ->
        Map.merge(common, %{kind: :handle_event, phase: :start})
    end
  end
end
