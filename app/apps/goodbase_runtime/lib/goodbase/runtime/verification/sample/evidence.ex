defmodule GoodBase.Runtime.Verification.Sample.Evidence do
  @moduledoc false

  alias GoodBase.Runtime.Diagnostics.Reducer
  alias GoodBase.Runtime.Verification.MetricRegistry
  alias GoodBase.Runtime.Verification.Sample.Projection

  @diagnostics ~w(live_view.handler db.queries db.total db.repeat)
  @terminal_keys ~w(root_id span_id view_id emitter_id evidence kind)

  @doc "Builds one trial from a sealed read, marking dependent metrics unavailable unless one root is confirmed."
  def reduce(ctx, read, selector) do
    cut = read.revision.cut
    diagnostics = MapSet.member?(ctx.grants, "diagnostics.v1")

    equality =
      diagnostics and Map.get(ctx, :equality, true) == true and enabled?(cut.coverage, :equality) and
        not Enum.any?(
          cut.coverage.gaps,
          &(&1.family in [:all, :equality] and &1.reason == :source_disabled)
        )

    with {:ok, rows} <- unique(read.rows, cut.epoch, equality) do
      events = Enum.map(rows, & &1.payload)
      candidates = Enum.filter(events, &root?/1)
      matches = Enum.filter(candidates, &(not hidden?(&1) and matches?(&1, selector)))
      gaps = discovery(read, candidates)
      project(ctx, %{read | rows: rows}, events, matches, gaps, diagnostics, equality)
    end
  end

  defp unique(rows, epoch, equality) do
    result =
      Enum.reduce_while(rows, %{}, fn
        %{epoch: ^epoch, visibility: :public, payload: %{"event_id" => id}} = row, seen ->
          row = if equality, do: row, else: %{row | equality: nil}

          case seen do
            %{^id => ^row} -> {:cont, seen}
            %{^id => _} -> {:halt, {:error, :snapshot_changed}}
            _ -> {:cont, Map.put(seen, id, row)}
          end

        %{epoch: other}, _ when other != epoch ->
          {:halt, {:error, :recorder_restarted}}

        _, _ ->
          {:halt, {:error, :invalid_projection}}
      end)

    case result do
      {:error, _} = error -> error
      index -> {:ok, Map.values(index) |> Enum.sort_by(&String.to_integer(&1.payload["seq"]))}
    end
  end

  defp root?(%{"kind" => "lv.event", "phase" => "start", "evidence" => "root"}), do: true
  defp root?(_), do: false

  defp matches?(%{"attrs" => %{"connected" => true, "view" => v, "event" => e}}, %{
         "view" => v,
         "event" => e
       }),
       do: true

  defp matches?(_, _), do: false

  defp hidden?(%{"attrs" => %{"connected" => false}}), do: false

  defp hidden?(%{"attrs" => attrs} = e) do
    attrs["connected"] != true or attrs["view"] in [nil, "other"] or
      attrs["event"] in [nil, "other"] or "redacted" in Map.get(e, "flags", [])
  end

  defp discovery(read, candidates) do
    cut = read.revision.cut
    coverage = cut.coverage

    common =
      for {true, code} <- [
            {read.scan_limit, "scan_limit"},
            {read.revision.missing != nil, "evicted"},
            {not enabled?(coverage, :lv), "capture_disabled"},
            {coverage.state != :covered and coverage.gaps == [] and is_nil(read.revision.missing),
             "unknown_coverage"},
            {Enum.any?(candidates, &hidden?/1), "redacted_selector"},
            {not read.scan_limit and is_nil(read.revision.missing) and
               not valid_claim?(cut, candidates), "missing_start"},
            {length(Enum.uniq_by(candidates, & &1["root_id"])) != length(candidates),
             "ambiguous_attribution"}
          ],
          do: gap(code)

    common ++ losses(coverage, [:all, :lv])
  end

  defp valid_claim?(%{match: :window}, _), do: true
  defp valid_claim?(%{match: :no_match}, []), do: true

  defp valid_claim?(%{match: claim, selector: s}, [start]) when is_map(claim) do
    start["root_id"] == claim.root_id and start["event_id"] == claim.root_event_id and
      start["mono_us"] == claim.start_us and start["view_id"] == s.view_id and
      matches?(start, %{"view" => s.view, "event" => s.event})
  end

  defp valid_claim?(_, _), do: false

  defp project(ctx, read, events, [start], [], diagnostics, equality) do
    members = Enum.filter(events, &(&1["root_id"] == start["root_id"]))
    stop = terminal(terminals(members), start)
    exceptions = Enum.filter(members, &(&1["phase"] == "exception"))
    losses = losses(read.revision.cut.coverage, [:job, :async, :render, :http])
    losses = if stop, do: losses, else: [gap("missing_stop") | losses]

    with {:ok, facts} <- diagnostics(read, start, diagnostics, equality) do
      metrics =
        facts
        |> Map.put("observation.roots", count("observation.roots", [start], []))
        |> Map.put("observation.exceptions", count("observation.exceptions", exceptions, losses))
        |> termination(stop)

      {:ok, Projection.build(ctx, read, start, stop, metrics, equality)}
    end
  end

  defp project(ctx, read, events, matches, gaps, _, equality) do
    dependent = if gaps == [], do: [gap("no_unique_root")], else: gaps

    metrics =
      unavailable(["observation.exceptions" | @diagnostics], dependent)
      |> Map.put("observation.roots", count("observation.roots", matches, gaps))

    spans = terminals(events)

    exceptional =
      Enum.find_value(matches, fn start ->
        case terminal(spans, start) do
          %{"phase" => "exception"} = stop -> stop
          _ -> nil
        end
      end)

    metrics = if exceptional, do: termination(metrics, exceptional), else: metrics
    {:ok, Projection.build(ctx, read, nil, nil, metrics, equality)}
  end

  defp terminals(events) do
    events |> Enum.filter(&(&1["phase"] in ~w(stop exception))) |> Enum.group_by(& &1["span_id"])
  end

  defp terminal(spans, start) do
    case spans[start["span_id"]] do
      [stop] ->
        if Map.take(stop, @terminal_keys) == Map.take(start, @terminal_keys) and
             stop["mono_us"] >= start["mono_us"] and stop["emitter_seq"] != start["emitter_seq"],
           do: stop

      _ ->
        nil
    end
  end

  defp termination(metrics, %{"phase" => "stop"}), do: metrics

  defp termination(metrics, stop) do
    code = if stop, do: "exceptional_root", else: "missing_stop"

    update_in(metrics["live_view.handler"], fn f ->
      %{f | "value" => nil, "gaps" => Enum.uniq([gap(code) | f["gaps"]])}
    end)
  end

  defp diagnostics(_, _, false, _),
    do: {:ok, unavailable(@diagnostics, [gap("unsupported_metric")])}

  defp diagnostics(read, start, true, equality) do
    case Reducer.facts(read.revision, read.rows, start["event_id"], equality: equality) do
      {:error, :unknown_focus} -> {:ok, unavailable(@diagnostics, [gap("ambiguous_attribution")])}
      {:error, :scan_limit} -> {:ok, unavailable(@diagnostics, [gap("scan_limit")])}
      result -> result
    end
  end

  defp count(name, events, gaps) do
    refs = Enum.map(events, &%{"kind" => "event", "id" => &1["event_id"]}) |> Enum.sort()
    n = length(refs)
    fact(name, if(gaps == [], do: n), n, gaps, refs)
  end

  defp unavailable(names, gaps), do: Map.new(names, &{&1, fact(&1, nil, 0, gaps, [])})

  defp fact(name, value, samples, gaps, refs) do
    {:ok, definition} = MetricRegistry.fetch(name)

    %{
      "unit" => definition.unit,
      "semantics" => definition.semantics,
      "value" => value,
      "population" => value,
      "samples" => samples,
      "gaps" => Enum.sort(Enum.uniq(gaps)),
      "refs" => Enum.take(refs, 2),
      "omitted_refs" => max(length(refs) - 2, 0)
    }
  end

  defp enabled?(coverage, family),
    do: family in coverage.enabled and family not in coverage.disabled

  defp losses(coverage, families) do
    for g <- coverage.gaps,
        g.family in families,
        do: %{"code" => loss_code(g), "lost" => g.count}
  end

  defp loss_code(%{reason: :open_span, family: family})
       when family in [:job, :async, :render, :http],
       do: "untracked_child"

  defp loss_code(g), do: reason(g.reason)

  defp reason(:root_start_missing), do: "missing_start"
  defp reason(:open_span), do: "missing_stop"
  defp reason(:source_disabled), do: "capture_disabled"
  defp reason(:reconciliation_incomplete), do: "scan_limit"

  defp reason(r) when r in [:mapping_lost, :context_lost, :parent_missing, :enqueue_unknown],
    do: "untracked_child"

  defp reason(r) when r in [:ingress_busy, :oversize, :projection, :handler_down], do: "dropped"
  defp reason(_), do: "unknown_coverage"
  defp gap(code), do: %{"code" => code, "lost" => nil}
end
