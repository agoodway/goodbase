defmodule GoodBase.Runtime.Production.Reads.Live do
  @moduledoc "Only sealed PASSIVE cuts enter the production projection."
  alias GoodBase.Runtime.Diagnostics.Reducer.Database
  alias GoodBase.Runtime.Production.{EventBuffer, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.Reads.{Cursor, Envelope}

  @doc "Project an authorized, normalized directory request on the selected boot."
  @spec read(map(), TenantGrant.grant(), map()) :: {:ok, map()} | {:error, atom()}
  def read(state, grant, request) do
    request = Map.merge(request, %{now: state.now.(), start: System.monotonic_time(:millisecond)})

    case grant.binding.operation do
      :observation -> detail(state, grant, request)
      :observations -> page(state, grant, request)
    end
  end

  defp page(state, grant, request) do
    args = request.params

    with {:ok, cursor} <- Cursor.open(state.cursor_key, grant, args, request.now) do
      opts = Map.merge(cursor.opts, %{limit: args["limit"], action: args["action"]})
      list(state, grant, request, cursor, opts)
    end
  end

  defp list(state, grant, request, cursor, opts) do
    with {:ok, page} <- EventBuffer.list(state.buffer, grant, opts) do
      rows = Enum.map(page.observations, &evidence(&1, state.release_id))
      losses = Enum.map(Map.keys(page.losses), &loss/1)
      gaps = if opts.limit < request.params["limit"], do: [:byte_limit | losses], else: losses

      result = %{
        as_of: DateTime.from_unix!(cursor.time, :microsecond) |> DateTime.to_iso8601(),
        data: %{
          "runtime_id" => state.runtime_id,
          "observations" => rows,
          "incidents" => nil,
          "suppression" => nil
        },
        next_cursor: Cursor.encode(cursor, page.next),
        coverage: Envelope.coverage("production_node", [:incomplete | gaps]),
        omitted: ["equality"]
      }

      envelope = Envelope.build(grant, request, result)

      case Envelope.size(envelope, state.policy) do
        {:ok, _} ->
          {:ok, envelope}

        _ when opts.limit > 1 ->
          list(state, grant, request, cursor, %{opts | limit: div(opts.limit, 2)})

        error ->
          error
      end
    end
  end

  defp loss(:expired), do: :expired
  defp loss(:eviction), do: :eviction
  defp loss(:context_lost), do: :attribution_loss
  defp loss(:sampling), do: :sampling
  defp loss(reason) when reason in [:ingress_busy, :capacity, :overload], do: :collector_overflow
  defp loss(_), do: :dropped

  defp detail(state, grant, request) do
    with {:ok, cut} <- EventBuffer.get(state.buffer, grant, request.params["id"]) do
      events = Enum.map(cut.events, &event/1)

      data =
        Map.merge(evidence(cut, state.release_id), %{"db" => database(cut), "events" => events})

      gaps = gaps(cut)

      result = %{
        data: data,
        as_of: DateTime.to_iso8601(request.now),
        next_cursor: nil,
        coverage: coverage(cut, gaps),
        omitted: ["equality"]
      }

      envelope = Envelope.build(grant, request, result)

      case Envelope.size(envelope, state.policy) do
        {:ok, _} ->
          {:ok, envelope}

        _ ->
          trim(
            envelope,
            events,
            coverage(cut, [:byte_limit | gaps]),
            state.policy
          )
      end
    end
  end

  defp coverage(cut, gaps) do
    interval = [cut.at, cut.terminal.at]
    coverage = Envelope.coverage("production_node", gaps, interval)

    case cut.events do
      [] ->
        coverage

      [first | _] ->
        last = List.last(cut.events)
        %{coverage | "observed" => [first["at"], last["at"]]}
    end
  end

  defp gaps(cut) do
    flags = [
      incomplete: true,
      eviction: cut.coverage.evicted > 0,
      dropped: cut.coverage.dropped > 0,
      collector_overflow: cut.coverage.pending > 0,
      clock_uncertainty: cut.at > cut.terminal.at
    ]

    for {code, true} <- flags, do: code
  end

  defp trim(envelope, events, coverage, policy) do
    empty = put_in(envelope, ["data", "events"], [])
    base = %{empty | "coverage" => coverage, "omitted" => ["events", "equality"]}
    remaining = Policy.limits(policy).response_bytes - byte_size(Jason.encode!(base))

    {rows, _} =
      Enum.reduce_while(events, {[], remaining}, fn event, {rows, left} ->
        bytes = byte_size(Jason.encode!(event)) + if(rows == [], do: 0, else: 1)
        if bytes <= left, do: {:cont, {[event | rows], left - bytes}}, else: {:halt, {rows, left}}
      end)

    final = put_in(base, ["data", "events"], Enum.reverse(rows))
    with {:ok, _} <- Envelope.size(final, policy), do: {:ok, final}
  end

  defp evidence(cut, release) do
    %{
      "observation_id" => cut.observation_id,
      "runtime_id" => cut.runtime_id,
      "release_id" => release,
      "action" => cut.action || "other",
      "epoch" => cut.epoch,
      "revision" => cut.revision,
      "started_at" => cut.at,
      "ended_at" => cut.terminal.at,
      "duration_us" => duration(cut.terminal.duration_us),
      "incident_id" => nil,
      "rule_id" => nil,
      "policy_version" => nil,
      "trigger_event_id" => nil,
      "triggered_at" => nil,
      "sealed_at" => nil,
      "expires_at" => nil,
      "threshold_us" => nil,
      "db" => nil,
      "events" => nil,
      "attachment" => nil
    }
  end

  defp event(event) do
    Map.take(event, ~w(event_id seq phase at kind))
    |> Map.put("shape", nil)
    |> Map.put("duration_us", duration(event["duration_us"]))
  end

  defp duration(n) when n in 0..9_007_199_254_740_991, do: n
  defp duration(_), do: nil

  defp database(cut) do
    queries =
      for %{"kind" => "db.query", "mono_us" => time} = e <- cut.events,
          time >= cut.start_us and time <= cut.terminal.mono_us,
          do: e

    facts = Database.summarize(queries)

    %{
      "observed_queries" => facts["completions"],
      "query_samples" => facts["query_us"]["samples"],
      "total_samples" => facts["total_us"]["samples"],
      "queue_samples" => facts["queue_us"]["samples"],
      "decode_samples" => facts["decode_us"]["samples"],
      "query_time_us" => sum(facts["query_us"]),
      "total_time_us" => sum(facts["total_us"]),
      "queue_time_us" => sum(facts["queue_us"]),
      "decode_time_us" => sum(facts["decode_us"]),
      "top_shape" => nil,
      "top_count" => nil
    }
  end

  defp sum(%{"population" => n, "samples" => n, "sum" => sum})
       when n > 0 and sum in 0..9_007_199_254_740_991, do: sum

  defp sum(_), do: nil
end
