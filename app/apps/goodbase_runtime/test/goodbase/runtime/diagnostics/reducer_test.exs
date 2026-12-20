defmodule GoodBase.Runtime.Diagnostics.ReducerTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Diagnostics.Reducer
  alias GoodBase.Runtime.Observation.{Cut, Event, Revision}
  alias GoodBase.Runtime.Verification.Fact

  @fixtures Path.expand("../../../fixtures", __DIR__)
  @view "GoodBaseWeb.AccountSettingsLive"
  @labels %{
    {"lv.event", "view"} => MapSet.new([@view]),
    {"lv.event", "event", @view} => MapSet.new(["save"]),
    {"lv.render", "view"} => MapSet.new([@view]),
    {"db.query", "repo"} => MapSet.new(["GoodBase.Repo", "Second"]),
    {"domain.event", "name"} => MapSet.new(["audit.logged"]),
    {"domain.event", "action"} => MapSet.new(["account.settings_updated"]),
    {"job.enqueue", "job"} => MapSet.new(["DeliverJob"]),
    {"job.perform", "job"} => MapSet.new(["DeliverJob"])
  }

  setup do
    save = fixture("events/save")
    selected = save["selected"]
    selector = selected["selector"]

    cut = %Cut{
      state: :sealed,
      runtime_id: save["runtime_id"],
      epoch: save["epoch"],
      observation_id: selected["observation_id"],
      selector: %{view: selector["view"], event: selector["event"], view_id: selector["view_id"]},
      match: %{
        root_id: selected["root_id"],
        root_event_id: selected["root_event_id"],
        start_us: 1_000_000
      },
      bounds: bounds(save["bounds"]),
      coverage: %{
        state: :covered,
        policy: "local-v1",
        enabled: [:lv, :db, :domain, :job, :render, :equality],
        disabled: [:http, :async],
        limitations: [:finite_horizon],
        gaps: [],
        trace: :clear
      }
    }

    {:ok, rev} = Revision.bind(cut, 0, selected["revision"])

    %{
      rev: rev,
      id: selected["root_event_id"],
      save: save,
      events: save["events"],
      keys: fixture("events/private")["equality_hex_by_event"]
    }
  end

  defp fixture(name), do: Path.join(@fixtures, name <> ".json") |> File.read!() |> Jason.decode!()

  defp bounds(b) do
    %{
      open_us: b["open_us"],
      close_us: b["close_us"],
      seal_us: b["seal_us"],
      after_seq: String.to_integer(b["after_seq"]),
      stop_seq: String.to_integer(b["stop_seq"]),
      through_seq: String.to_integer(b["through_seq"])
    }
  end

  defp rows(ctx) do
    Enum.map(ctx.events, fn event ->
      {seq, payload} = Map.pop!(event, "seq")

      key =
        case ctx.keys[event["event_id"]] do
          nil -> :disabled
          hex -> {:epoch_hmac, Base.decode16!(hex, case: :lower)}
        end

      epoch = ctx.rev.cut.epoch
      assert {:ok, staged} = Event.stage(epoch, payload, @labels, key)
      assert {:ok, row} = Event.commit(staged, epoch, String.to_integer(seq))
      row
    end)
  end

  defp analyze(ctx, opts \\ [equality: true]) do
    assert {:ok, result} = Reducer.reduce(ctx.rev, rows(ctx), ctx.id, opts)
    for {name, fact} <- result["metrics"], do: assert(Fact.validate(name, fact) == :ok)
    result
  end

  test "the selected fixture reproduces exact facts, finding IDs and evidence in any order",
       ctx do
    expected = fixture("facts/save.facts")
    diagnostic = fixture("facts/save.diagnostics")
    result = analyze(ctx)
    assert result == analyze(%{ctx | events: Enum.reverse(ctx.events) ++ ctx.events})

    assert result["metrics"] ==
             Map.drop(expected["metrics"], ~w(observation.roots observation.exceptions))

    assert {:ok, result["metrics"]} == Reducer.facts(ctx.rev, rows(ctx), ctx.id, equality: true)
    assert :ok == Fact.validate_set(Map.merge(expected["metrics"], result["metrics"]))

    assert MapSet.new(result["findings"], & &1["id"]) ==
             MapSet.new(diagnostic["findings"], & &1["id"])

    assert [
             %{"duration_us" => 180_000},
             %{"query_us_sum" => 33_000, "count" => 3},
             %{"operation" => "begin", "queue_us_sum" => 32_000}
           ] = result["findings"]

    assert %{
             "completions" => 4,
             "controls" => 1,
             "statements" => 3,
             "queue_us" => %{"samples" => 1},
             "decode_us" => %{"samples" => 3},
             "query_us" => %{"sum" => 35_000}
           } = result["focus"]["db"]

    assert result["repos"] == expected["repos"]
    assert result["renders"] == []
    assert result["coverage"]["status"] == "complete"
    encoded = Jason.encode!(result)
    refute encoded =~ ctx.save["unrelated"]["root_id"]
    refute encoded =~ ctx.save["unrelated"]["root_event_id"]
    refute encoded =~ String.duplicate("ab", 32)
    refute :erlang.term_to_binary(result) =~ :binary.copy(<<171>>, 32)
  end

  test "private trace rows inside the window never enter diagnostics", ctx do
    trace = fixture("events/private")["trace"]
    {seq, payload} = Map.pop!(trace["point"], "seq")

    policy = %{
      process_id: trace["process_id"],
      trace_id: trace["trace_id"],
      definitions: trace["definitions"]
    }

    epoch = ctx.rev.cut.epoch
    assert {:ok, staged} = Event.trace(epoch, payload, policy)
    assert {:ok, private} = Event.commit(staged, epoch, String.to_integer(seq))

    cut = %{
      ctx.rev.cut
      | selector: :window,
        match: :window,
        observation_id: ctx.save["window"],
        bounds: %{ctx.rev.cut.bounds | through_seq: 103}
    }

    ctx = put_in(ctx.rev.cut, cut)
    expected = analyze(ctx)

    assert {:ok, ^expected} =
             Reducer.reduce(ctx.rev, [private | rows(ctx)], ctx.id, equality: true)
  end

  test "equality requires reader and capture permission even when keys survive", ctx do
    denied = put_in(ctx.rev.cut.coverage.disabled, [:equality])

    for result <- [analyze(ctx, []), analyze(denied), analyze(%{ctx | keys: %{}})] do
      assert result["metrics"]["db.queries"]["value"] == 4
      assert result["metrics"]["db.total"]["value"] == 70_000

      assert %{
               "population" => 3,
               "samples" => 0,
               "value" => nil,
               "gaps" => [%{"code" => "equality_denied"}]
             } =
               result["metrics"]["db.repeat"]

      refute Jason.encode!(result) =~ "fingerprint"
    end
  end

  test "a supplied zero participates in total while a missing total does not", ctx do
    zero = %{ctx | events: List.update_at(ctx.events, 4, &Map.put(&1, "duration_us", 0))}
    missing = %{ctx | events: List.update_at(ctx.events, 4, &Map.delete(&1, "duration_us"))}
    assert analyze(zero)["metrics"]["db.total"]["value"] == 58_000
    result = analyze(missing)

    assert %{
             "population" => 4,
             "samples" => 3,
             "value" => nil,
             "gaps" => [%{"code" => "missing_duration"}]
           } = result["metrics"]["db.total"]

    assert result["metrics"]["db.repeat"]["value"] == 1
    assert result["focus"]["db"]["total_us"]["sum"] == 58_000
  end

  test "empty covered and disabled populations differ", ctx do
    empty = fixture("events/cases")["empty"]
    ctx = put_in(ctx.rev.cut.bounds, bounds(empty["bounds"]))
    ctx = %{ctx | events: empty["events"]}
    metrics = analyze(ctx)["metrics"]

    for name <- ~w(db.queries db.total db.repeat) do
      assert %{"population" => 0, "samples" => 0, "value" => 0} = metrics[name]
    end

    disabled = put_in(ctx.rev.cut.coverage.disabled, [:db])
    assert analyze(disabled)["metrics"]["db.queries"]["value"] == nil
    assert analyze(ctx, [])["metrics"]["db.repeat"]["value"] == nil
  end

  test "dropped query preserves observed samples and handler without certifying negatives", ctx do
    drop = fixture("events/cases")["dropped_query"]
    gap = %{family: :db, reason: :ingress_busy, scope: :node, count: 1, impact: :possible}
    ctx = put_in(ctx.rev.cut.coverage.gaps, [gap])
    ctx = put_in(ctx.rev.cut.coverage.state, :partial)

    result =
      analyze(%{ctx | events: Enum.reject(ctx.events, &(&1["event_id"] == drop["event_id"]))})

    assert result["metrics"]["live_view.handler"]["value"] == 180_000

    for {name, samples} <- [{"db.queries", 3}, {"db.total", 3}, {"db.repeat", 2}] do
      assert %{
               "population" => nil,
               "samples" => ^samples,
               "value" => nil,
               "gaps" => [%{"code" => "dropped", "lost" => 1}]
             } = result["metrics"][name]
    end
  end

  test "unscoped loss invalidates every metric while unrelated job loss stays scoped", ctx do
    gap = %{family: :all, scope: :node, count: 1, impact: :possible, reason: :projection}
    ctx = put_in(ctx.rev.cut.coverage.state, :partial)
    all = analyze(put_in(ctx.rev.cut.coverage.gaps, [gap]))
    for {_, fact} <- all["metrics"], do: assert(is_nil(fact["value"]))
    job = analyze(put_in(ctx.rev.cut.coverage.gaps, [%{gap | family: :job}]))
    assert job["coverage"]["status"] == "partial"

    assert job["metrics"] ==
             Map.drop(
               fixture("facts/save.facts")["metrics"],
               ~w(observation.roots observation.exceptions)
             )
  end

  test "trace contamination affects only timing", ctx do
    for state <- [:active, :unknown] do
      metrics = analyze(put_in(ctx.rev.cut.coverage.trace, state))["metrics"]
      assert metrics["db.queries"]["value"] == 4
      assert metrics["db.repeat"]["value"] == 1
      assert metrics["db.total"]["value"] == nil
      assert metrics["live_view.handler"]["value"] == nil
    end
  end

  test "an open or exceptional callback never supplies a normal handler measurement", ctx do
    open = analyze(%{ctx | events: List.delete_at(ctx.events, 9)})
    assert open["focus"]["outcome"] == "open"
    assert open["metrics"]["db.queries"]["value"] == nil
    assert open["metrics"]["live_view.handler"]["value"] == nil

    failed =
      analyze(%{ctx | events: List.update_at(ctx.events, 9, &Map.put(&1, "phase", "exception"))})

    assert failed["focus"]["outcome"] == "exception"

    assert failed["metrics"]["live_view.handler"]["gaps"] == [
             %{"code" => "exceptional_root", "lost" => nil}
           ]
  end

  test "rejected inputs never select an alternate invocation", ctx do
    rows = rows(ctx)

    assert {:error, :unknown_focus} =
             Reducer.reduce(ctx.rev, rows, ctx.save["unrelated"]["root_event_id"])

    assert {:error, :observation_open} =
             Reducer.reduce(put_in(ctx.rev.cut.state, :open).rev, rows, ctx.id)

    assert {:error, :recorder_restarted} =
             Reducer.reduce(ctx.rev, [%{hd(rows) | epoch: "old"}], ctx.id)

    assert {:error, :unknown_focus} = Reducer.reduce(%{ctx.rev | missing: {91, 94}}, rows, ctx.id)
    assert {:error, :scan_limit} = Reducer.reduce(ctx.rev, [], ctx.id, scan_limit: true)
    assert analyze(ctx, scan_limit: true)["metrics"]["db.queries"]["value"] == nil
  end

  test "adjacency requires the immediately following connected render in a window", ctx do
    cut = %{ctx.rev.cut | match: :window, selector: :window, observation_id: ctx.save["window"]}
    window = put_in(ctx.rev.cut, cut)
    result = analyze(window)
    assert [%{"relation" => "adjacent", "link_confidence" => "low"}] = result["renders"]
    assert result["metrics"]["db.queries"]["value"] == 4
    refute Jason.encode!(result) =~ ctx.save["unrelated"]["root_id"]
    refute hd(result["findings"])["id"] == hd(analyze(ctx)["findings"])["id"]
    later = List.update_at(ctx.events, 10, &Map.put(&1, "mono_us", 1_190_001))
    assert analyze(%{window | events: later})["renders"] == []
  end

  test "conflicting duplicate points are isolated and broken edges stay unattributed", ctx do
    query = Enum.at(ctx.events, 4)
    duplicate = put_in(query["attrs"]["result"], "error")
    conflict = analyze(%{ctx | events: [duplicate | ctx.events]})
    assert conflict["metrics"]["db.queries"]["value"] == nil
    assert conflict["focus"]["db"]["completions"] == 3
    assert conflict == analyze(%{ctx | events: ctx.events ++ [duplicate]})

    wrong = Map.put(query, "parent_span_id", Enum.at(ctx.events, 1)["span_id"])
    broken = analyze(%{ctx | events: List.replace_at(ctx.events, 4, wrong)})
    assert broken["coverage"]["unattributed_queries"] == 1
    assert broken["metrics"]["db.queries"]["value"] == nil
    assert broken["metrics"]["live_view.handler"]["value"] == 180_000
  end

  test "late job work uses the explicit enqueue edge and stays outside callback totals", ctx do
    late = fixture("events/late_job")

    events =
      Enum.map(ctx.events, fn e ->
        Map.put(
          e,
          "emitter_seq",
          Map.get(late["emitter_seq_overrides"], e["event_id"], e["emitter_seq"])
        )
      end)

    [enqueue, start, stop] = late["events"]

    query =
      Enum.at(events, 3)
      |> Map.merge(%{
        "event_id" => id("ev_", 32),
        "span_id" => id("sp_", 32),
        "parent_span_id" => start["span_id"],
        "emitter_id" => start["emitter_id"],
        "emitter_seq" => "2",
        "mono_us" => 1_320_000,
        "seq" => "106"
      })

    ctx = put_in(ctx.rev.cut.bounds, %{bounds(late["bounds"]) | through_seq: 106})

    result =
      analyze(%{
        ctx
        | events: [query, enqueue, start, Map.put(stop, "emitter_seq", "3") | events]
      })

    assert result["metrics"]["db.total"]["value"] == 70_000

    assert [_, %{"stage" => "async", "late" => true, "db" => %{"completions" => 1}}] =
             result["owners"]
  end

  test "nested synchronous work rolls up once and repeats never cross owners", ctx do
    [a, b, c] = Enum.slice(ctx.events, 4, 3)
    nested = child(ctx, "lv.component_update", 20, %{})

    events = [
      a,
      nested,
      Map.put(b, "parent_span_id", nested["span_id"]),
      Map.put(c, "parent_span_id", nested["span_id"]),
      finish(nested, 21, 12_000)
    ]

    result = analyze(sequence(ctx, events))
    assert result["metrics"]["db.queries"]["value"] == 3
    assert result["metrics"]["db.repeat"]["value"] == 0
    assert [%{"db" => %{"completions" => 1}}, %{"db" => %{"completions" => 2}}] = result["owners"]
  end

  test "three explicit top-level renders have separate owners, repeat and slow rules", ctx do
    attrs = %{"view" => @view, "connected" => true, "force" => false}

    events =
      Enum.flat_map(1..3, fn n ->
        start = child(ctx, "lv.render", 20 + n, attrs)

        query =
          Enum.at(ctx.events, 3)
          |> Map.merge(%{
            "parent_span_id" => start["span_id"],
            "event_id" => id("ev_", 30 + n),
            "span_id" => id("sp_", 30 + n)
          })

        [start, query, finish(start, 40 + n, if(n == 1, do: 50_000, else: 49_999))]
      end)

    result = analyze(sequence(ctx, events))
    assert result["metrics"]["db.queries"]["value"] == 0
    assert result["finding_counts"]["live.render_repeat"]["count"] == 1
    assert result["finding_counts"]["live.render_slow"]["count"] == 1
    assert length(result["renders"]) == 3
  end

  test "volume folds at eighty percent and failed statements and writes never form repeats",
       ctx do
    for {n, selects, volume, folded} <- [{19, 15, 0, 0}, {20, 15, 1, 0}, {20, 16, 0, 1}] do
      queries =
        for i <- 1..n do
          query = select(ctx, i)

          cond do
            i <= selects -> query
            i == n -> put_in(query["attrs"]["result"], "error")
            true -> put_in(query["attrs"]["operation"], "UPDATE")
          end
        end

      result = analyze(sequence(ctx, queries))
      assert result["focus"]["db"]["errors"] == 1
      assert result["suppressed"] == folded
      assert result["finding_counts"]["db.volume"]["count"] == volume
      assert result["metrics"]["db.repeat"]["population"] == selects
      assert result["metrics"]["db.repeat"]["value"] == 1
    end
  end

  test "failed controls count once, idle is excluded and queue limits are per repo", ctx do
    for {values, count} <- [
          {[9_999], 0},
          {[10_000], 1},
          {[9_000, 9_000, 6_999], 0},
          {[9_000, 9_000, 7_000], 1}
        ] do
      queries =
        for {us, i} <- Enum.with_index(values) do
          query = select(ctx, i)

          Map.put(query, "attrs", %{
            "operation" => "BEGIN",
            "repo" => "GoodBase.Repo",
            "result" => "error",
            "idle_us" => 99_000,
            "queue_us" => us
          })
        end

      result = analyze(sequence(ctx, queries))
      assert result["focus"]["db"]["statements"] == 0
      assert result["metrics"]["db.total"]["value"] == 12_000 * length(values)
      assert result["finding_counts"]["db.pool_wait"]["count"] == count
    end

    split =
      for i <- 1..3 do
        query = put_in(select(ctx, i)["attrs"]["queue_us"], 9_000)
        if i == 3, do: put_in(query["attrs"]["repo"], "Second"), else: query
      end

    result = analyze(sequence(ctx, split))
    assert result["metrics"]["db.repeat"]["value"] == 0
    assert result["finding_counts"]["db.pool_wait"]["count"] == 0
  end

  test "group overflow leaves scalar counts exact", ctx do
    queries = Enum.map(1..1_001, &select(ctx, &1))

    keys =
      Map.new(Enum.with_index(queries), fn {q, n} ->
        {q["event_id"], Base.encode16(<<n::256>>, case: :lower)}
      end)

    result = analyze(%{sequence(ctx, queries) | keys: keys})
    assert result["metrics"]["db.queries"]["value"] == 1_001

    assert %{"samples" => 1_000, "value" => nil, "gaps" => [%{"code" => "scan_limit"}]} =
             result["metrics"]["db.repeat"]
  end

  test "worked window ranks the render independently from the 16 callback completions", ctx do
    reads = for i <- 1..12, do: put_in(select(ctx, i)["attrs"]["query_us"], 8_000)
    writes = for i <- 13..14, do: put_in(select(ctx, i)["attrs"]["operation"], "UPDATE")
    control = Enum.at(ctx.events, 3)

    commit =
      Map.put(select(ctx, 15), "attrs", %{
        "operation" => "COMMIT",
        "result" => "ok",
        "repo" => "GoodBase.Repo"
      })

    trial = sequence(ctx, [control] ++ reads ++ writes ++ [commit])
    [render, stop] = Enum.take(ctx.events, -2)
    render = Map.merge(render, %{"seq" => "109", "emitter_seq" => "19", "mono_us" => 1_001_000})
    stop = Map.merge(stop, %{"seq" => "110", "emitter_seq" => "20", "duration_us" => 62_000})
    bounds = %{trial.rev.cut.bounds | stop_seq: 110, through_seq: 110}

    cut = %{
      trial.rev.cut
      | match: :window,
        selector: :window,
        observation_id: ctx.save["window"],
        bounds: bounds
    }

    trial = put_in(trial.rev.cut, cut)
    result = analyze(%{trial | events: Enum.reverse(trial.events ++ [render, stop])})

    assert %{"completions" => 16, "statements" => 14, "queue_us" => %{"samples" => 1}} =
             result["focus"]["db"]

    assert [
             %{"code" => "live.event_slow"},
             %{"code" => "db.repeat", "count" => 12, "query_us_sum" => 96_000},
             %{"code" => "live.render_slow", "confidence" => "high"},
             %{"code" => "db.pool_wait"}
           ] = result["findings"]

    assert [%{"link_confidence" => "low"}] = result["renders"]
    assert result["metrics"]["live_view.handler"]["value"] == 180_000
  end

  test "the event threshold includes exactly 100 ms", ctx do
    for {duration, expected} <- [{99_999, 0}, {100_000, 1}] do
      events = List.update_at(ctx.events, 9, &Map.put(&1, "duration_us", duration))
      result = analyze(%{ctx | events: events})
      assert result["finding_counts"]["live.event_slow"]["count"] == expected
    end
  end

  test "a sequence hole cannot turn partial input into a complete sample", ctx do
    result = analyze(%{ctx | events: List.delete_at(ctx.events, 4)})
    assert result["metrics"]["db.queries"]["value"] == nil
    assert result["metrics"]["db.repeat"]["value"] == nil
  end

  defp id(prefix, n), do: prefix <> String.pad_leading(Integer.to_string(n), 32, "0")

  defp child(ctx, kind, n, attrs) do
    root = hd(ctx.events)

    Map.merge(root, %{
      "kind" => kind,
      "event_id" => id("ev_", n),
      "span_id" => id("sp_", n),
      "evidence" => "scoped",
      "parent_span_id" => root["span_id"],
      "attrs" => attrs
    })
  end

  defp finish(start, n, us),
    do: Map.merge(start, %{"event_id" => id("ev_", n), "phase" => "stop", "duration_us" => us})

  defp select(ctx, n) do
    Enum.at(ctx.events, 4)
    |> Map.merge(%{"event_id" => id("ev_", n + 100), "span_id" => id("sp_", n + 100)})
  end

  defp sequence(ctx, inner) do
    events = [hd(ctx.events) | inner] ++ [Enum.at(ctx.events, 9)]

    events =
      for {e, i} <- Enum.with_index(events, 1) do
        Map.merge(e, %{
          "emitter_seq" => to_string(i),
          "seq" => to_string(i + 90),
          "mono_us" => 999_999 + i
        })
      end

    keys =
      for %{"attrs" => %{"operation" => "SELECT"}} = e <- inner,
          into: %{},
          do: {e["event_id"], String.duplicate("ab", 32)}

    upper = 90 + length(events)
    ctx = put_in(ctx.rev.cut.bounds, %{ctx.rev.cut.bounds | stop_seq: upper, through_seq: upper})
    %{ctx | events: events, keys: keys}
  end
end
