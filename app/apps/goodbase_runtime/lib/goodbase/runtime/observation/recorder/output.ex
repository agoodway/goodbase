defmodule GoodBase.Runtime.Observation.Recorder.Output do
  @moduledoc "Public metadata, page and coverage projections. Never encode an internal session or row."

  alias GoodBase.Runtime.Observation.Cuts.Coverage

  @doc "Projects a recorder result into public data and summarizes coverage and pagination gaps."
  @spec render(binary(), term(), map()) :: {:ok, map(), list()}
  def render("observe.status", {point, views, health, service}, _) do
    oldest = if point.oldest_us, do: decimal(point.evicted_through + 1)

    losses =
      for {{family, reason}, count} <- Enum.sort(point.losses) do
        gap(Coverage.gap(family, reason, :node, :possible, count))
      end

    intervals =
      Map.new(health.intervals, fn {family, pair} ->
        {Atom.to_string(family), Tuple.to_list(pair)}
      end)

    data = %{
      "schema" => "observation.v1",
      "epoch" => point.epoch,
      "anchor_utc" => DateTime.to_iso8601(service.anchor),
      "enabled" => names(health.enabled),
      "oldest_seq" => oldest,
      "latest_seq" => decimal(point.latest_seq),
      "oldest_us" => point.oldest_us,
      "losses" => losses,
      "limits" => service.limits,
      "intervals" => intervals,
      "occupancy" => %{
        "records" => point.latest_seq - point.evicted_through,
        "bytes" => point.bytes,
        "ingress" => point.pending,
        "sessions" => point.sessions,
        "active" => point.active,
        "bindings" => views.bindings,
        "staged_bindings" => views.staged,
        "rejected_bindings" => views.rejected
      }
    }

    {:ok, data, []}
  end

  def render(op, %{cut: cut} = result, p) do
    data = %{
      "schema" => "observation.v1",
      "epoch" => cut.epoch,
      "coverage" => coverage(cut.coverage),
      "bounds" => bounds(cut.bounds),
      "missing" => missing(result.missing)
    }

    data =
      if op == "observe.recent",
        do: Map.put(data, "since_ms", p["since_ms"]),
        else: Map.merge(data, session(result))

    data = if Map.has_key?(result, :events), do: Map.merge(data, page(result)), else: data
    gaps = if cut.coverage.state == :covered, do: [], else: [rollup("unavailable")]
    {:ok, data, pagination(data, p, gaps)}
  end

  defp pagination(%{"next_cursor" => cursor} = data, p, gaps) when is_binary(cursor) do
    code =
      cond do
        length(data["events"]) == p["limit"] -> "row_limit"
        data["examined"] == 2000 -> "scan_limit"
        true -> "byte_limit"
      end

    [rollup(code) | gaps]
  end

  defp pagination(_, _, gaps), do: gaps

  defp rollup(code), do: %{"section" => "observation", "code" => code, "count" => nil}

  defp page(result) do
    %{
      "events" => result.events,
      "examined" => result.examined,
      "snapshot" => result.snapshot,
      "next_cursor" => result.next_cursor
    }
  end

  defp session(%{cut: cut} = s) do
    claim = if is_map(cut.match), do: cut.match, else: %{}

    %{
      "observation_id" => cut.observation_id,
      "state" => Atom.to_string(cut.state),
      "root_id" => claim[:root_id],
      "root_event_id" => claim[:root_event_id],
      "match" => if(is_map(cut.match), do: "claimed", else: Atom.to_string(cut.match)),
      "selector" => selector(cut.selector),
      "expires_us" => s.expires_us,
      "grace_ms" => s.grace_ms,
      "revision" => s.revision
    }
  end

  defp selector(:window), do: %{"mode" => "window"}

  defp selector(s),
    do: %{"mode" => "next_event", "view_id" => s.view_id, "view" => s.view, "event" => s.event}

  defp bounds(b) do
    %{
      "open_us" => b.open_us,
      "close_us" => b.close_us,
      "seal_us" => b.seal_us,
      "after_seq" => decimal(b.after_seq),
      "stop_seq" => decimal(b.stop_seq),
      "through_seq" => decimal(b.through_seq)
    }
  end

  defp missing(nil), do: nil
  defp missing({first, last}), do: [decimal(first), decimal(last)]
  defp decimal(nil), do: nil
  defp decimal(n), do: Integer.to_string(n)
  defp names(list), do: Enum.map(list, &Atom.to_string/1)

  defp coverage(c) do
    %{
      "state" => Atom.to_string(c.state),
      "policy" => c.policy,
      "trace" => Atom.to_string(c.trace),
      "enabled" => names(c.enabled),
      "disabled" => names(c.disabled),
      "limitations" => names(c.limitations),
      "gaps" => Enum.map(c.gaps, &gap/1)
    }
  end

  defp gap(g) do
    data = %{
      "family" => Atom.to_string(g.family),
      "reason" => Atom.to_string(g.reason),
      "scope" => Atom.to_string(g.scope),
      "impact" => Atom.to_string(g.impact),
      "count" => g.count
    }

    if Map.has_key?(g, :interval_us),
      do: Map.put(data, "interval_us", Tuple.to_list(g.interval_us)),
      else: data
  end
end
