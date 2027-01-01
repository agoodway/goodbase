defmodule GoodBase.Runtime.Observation.EventContractTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Observation.{Cut, Event, Revision, Schema}

  @fixtures Path.expand("../../../fixtures/events", __DIR__)
  @view "GoodBaseWeb.AccountSettingsLive"
  @labels %{
    {"lv.event", "view"} => MapSet.new([@view]),
    {"lv.event", "event", @view} => MapSet.new(["save"]),
    {"lv.render", "view"} => MapSet.new([@view]),
    {"db.query", "repo"} => MapSet.new(["GoodBase.Repo"]),
    {"domain.event", "name"} => MapSet.new(["audit.logged"]),
    {"domain.event", "action"} => MapSet.new(["account.settings_updated"]),
    {"job.enqueue", "job"} => MapSet.new(["DeliverJob"]),
    {"job.perform", "job"} => MapSet.new(["DeliverJob"])
  }

  defp fixture(name), do: Path.join(@fixtures, name <> ".json") |> File.read!() |> Jason.decode!()

  setup do
    save = fixture("save")
    private = fixture("private")
    assert private["epoch"] == save["epoch"]
    selected = cut(save, "selected")
    assert Jason.decode!(Jason.encode!(selected.coverage)) == save["coverage"]
    rows = Enum.map(save["events"], &commit(&1, save["epoch"], private["equality_hex_by_event"]))
    %{save: save, private: private, rows: rows, selected: selected, cases: fixture("cases")}
  end

  defp cut(save, which) do
    trial = save[which]
    selector = trial["selector"]

    %Cut{
      runtime_id: save["runtime_id"],
      epoch: save["epoch"],
      observation_id: trial["observation_id"],
      state: :sealed,
      selector: %{view_id: selector["view_id"], view: selector["view"], event: selector["event"]},
      match: %{
        root_id: trial["root_id"],
        root_event_id: trial["root_event_id"],
        start_us:
          Enum.find(save["events"], &(&1["event_id"] == trial["root_event_id"]))["mono_us"]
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
  end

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

  defp window(ctx),
    do: %{ctx.selected | selector: :window, match: :window, observation_id: ctx.save["window"]}

  defp commit(event, epoch, keys \\ %{}) do
    {seq, data} = Map.pop!(event, "seq")

    policy =
      case keys[data["event_id"]] do
        nil -> :disabled
        hex -> {:epoch_hmac, Base.decode16!(hex, case: :lower)}
      end

    assert {:ok, staged} = Event.stage(epoch, data, @labels, policy)
    assert :hidden = Event.public(staged)
    assert {:ok, row} = Event.commit(staged, epoch, String.to_integer(seq))
    assert {:ok, ^event} = Event.public(row)
    assert row.bytes == byte_size(Jason.encode!(event)) + if(row.equality, do: 32, else: 0)
    row
  end

  defp members(cut, rows) do
    for row <- rows, {:ok, event} <- [Cut.project(cut, row)], do: event
  end

  defp seqs(events), do: Enum.map(events, & &1["seq"])
  defp ids(events), do: events |> Enum.map(& &1["event_id"]) |> Enum.sort()

  test "one connected save, independent second save and adjacent window-only render", ctx do
    selected = members(ctx.selected, ctx.rows)
    assert seqs(selected) == List.flatten(ctx.cases["selected_pages"])
    assert seqs(members(cut(ctx.save, "unrelated"), ctx.rows)) == ctx.cases["unrelated"]
    timeline = members(window(ctx), ctx.rows)
    assert seqs(timeline) == ctx.cases["window"]
    assert Enum.all?(timeline, &(&1["late"] == false))

    assert [
             %{"phase" => "start", "attrs" => %{"connected" => true, "event" => "save"}} = start,
             begin_query,
             a,
             b,
             c,
             audit,
             stop
           ] = selected

    assert start["event_id"] == ctx.selected.match.root_event_id
    assert start["span_id"] == stop["span_id"]
    assert start["root_id"] != start["event_id"]
    assert audit["attrs"]["action"] == "account.settings_updated"
    assert stop["mono_us"] - start["mono_us"] == stop["duration_us"]
    expected = ctx.cases["expected"]
    assert stop["duration_us"] == expected["handler_us"]
    assert begin_query["attrs"]["queue_us"] == 32_000
    queries = [begin_query, a, b, c]
    assert Enum.map(queries, & &1["attrs"]["operation"]) == ~w(BEGIN SELECT SELECT SELECT)

    assert Enum.all?(
             queries,
             &(&1["parent_span_id"] == start["span_id"] and &1["attrs"]["result"] == "ok")
           )

    assert length(queries) == expected["db.queries"]
    assert length([a, b, c]) == expected["statements"]
    assert Enum.sum(Enum.map(queries, & &1["duration_us"])) == expected["db.total"]
    assert [render, _] = Enum.filter(timeline, &(&1["kind"] == "lv.render"))
    assert render["view_id"] == stop["view_id"]
    assert render["emitter_id"] == stop["emitter_id"]
    assert String.to_integer(render["emitter_seq"]) == String.to_integer(stop["emitter_seq"]) + 1
    assert (render["mono_us"] - stop["mono_us"]) in 0..10_000
    assert render["root_id"] != stop["root_id"]
    {:ok, origin, 0} = DateTime.from_iso8601(ctx.save["origin"])

    for event <- timeline do
      {:ok, at, 0} = DateTime.from_iso8601(event["at"])
      assert DateTime.diff(at, origin, :microsecond) == event["mono_us"]
    end
  end

  test "reverse staging changes commit order only, including a terminal arriving before its start",
       ctx do
    reversed =
      ctx.save["events"]
      |> Enum.reverse()
      |> Enum.with_index(91)
      |> Enum.map(fn {event, seq} ->
        commit(Map.put(event, "seq", Integer.to_string(seq)), ctx.selected.epoch)
      end)

    for cut <- [ctx.selected, cut(ctx.save, "unrelated"), window(ctx)] do
      forward = members(cut, ctx.rows)
      backward = members(cut, reversed)
      assert ids(forward) == ids(backward)

      assert Enum.map(backward, & &1["emitter_seq"]) ==
               Enum.reverse(Enum.map(forward, & &1["emitter_seq"]))
    end

    assert hd(members(ctx.selected, reversed))["phase"] == "stop"
  end

  test "private equality is scoped to the reader, charged, and absent from all public rows",
       ctx do
    keyed =
      for row <- ctx.rows,
          row.equality != nil,
          {:ok, _} <- [Cut.project(ctx.selected, row)],
          do: row

    assert length(keyed) == 3
    assert length(Enum.uniq_by(keyed, & &1.equality)) == ctx.cases["expected"]["db.repeat"]

    for row <- keyed do
      refute inspect(row) =~ "equality"
      assert {:error, _} = Jason.encode(row)
    end

    plain = Enum.map(ctx.save["events"], &commit(&1, ctx.selected.epoch))
    assert Enum.all?(plain, &is_nil(&1.equality))
    assert members(window(ctx), plain) == members(window(ctx), ctx.rows)

    assert ctx.cases["disabled_equality"] == %{
             "db.queries" => 4,
             "db.total" => 70_000,
             "db.repeat" => nil
           }
  end

  test "invalid fields, unregistered labels and malformed measurements fail closed before admission",
       ctx do
    epoch = ctx.selected.epoch
    start = hd(ctx.rows).payload |> Map.delete("seq")
    query = Enum.at(ctx.rows, 4).payload |> Map.delete("seq")

    for field <- ~w(sql binds params digest equality query_key observation_id trace_id seq late) do
      assert {:error, :projection} = Event.stage(epoch, Map.put(query, field, "CANARY"), @labels)

      assert {:error, :projection} =
               Event.stage(epoch, put_in(query, ["attrs", field], "CANARY"), @labels)
    end

    for bad <- [
          put_in(start, ["attrs", "event"], "CANARY"),
          put_in(start, ["attrs", "view"], "other"),
          %{start | "at" => "2026-12-13T15:00:01Z"},
          %{start | "event_id" => "ev_a"},
          %{query | "phase" => "stop"},
          %{query | "emitter_seq" => "01"},
          %{query | "duration_us" => -1},
          %{query | "evidence" => "unlinked"},
          Map.delete(query, "parent_span_id"),
          Map.put(query, "flags", ["CANARY"]),
          put_in(query, ["attrs", "queue_us"], 1.0)
        ] do
      assert {:error, :projection} = Event.stage(epoch, bad, @labels)
    end

    assert {:error, :projection} = Event.stage(epoch, query, @labels, {:epoch_hmac, "CANARY"})
    assert {:error, :projection} = Event.stage(epoch, start, @labels, {:epoch_hmac, <<0::256>>})
    assert {:ok, missing} = Event.stage(epoch, Map.delete(query, "duration_us"), @labels)
    refute Map.has_key?(missing.payload, "duration_us")
    label = String.duplicate(<<1>>, 96)

    labels =
      Map.new(~w(view component event), fn k ->
        slot = if k == "event", do: {"lv.event", k, label}, else: {"lv.event", k}
        {slot, MapSet.new([label])}
      end)

    large = %{start | "attrs" => %{"view" => label, "component" => label, "event" => label}}
    assert {:error, :oversize} = Event.stage(epoch, large, labels)
  end

  test "a retained label cannot pin its source buffer, and measured zero survives stamping",
       ctx do
    source = String.duplicate("x", 8192) <> String.duplicate("r", 96)
    route = binary_part(source, 8192, 96)
    assert :binary.referenced_byte_size(route) > 96

    event =
      List.last(ctx.rows).payload
      |> Map.drop(["seq", "view_id"])
      |> Map.merge(%{
        "kind" => "http.request",
        "duration_us" => 0,
        "attrs" => %{"route" => route, "method" => "GET"}
      })

    labels = %{{"http.request", "route"} => MapSet.new([route])}
    assert {:ok, row} = Event.stage(ctx.selected.epoch, event, labels)
    assert :binary.referenced_byte_size(row.payload["attrs"]["route"]) == 96
    assert {:ok, committed} = Event.commit(row, ctx.selected.epoch, 9_223_372_036_854_775_807)
    assert committed.bytes == row.bytes
    assert {:ok, %{"duration_us" => 0}} = Event.public(committed)
  end

  test "scalar checks agree with their regex and calendar definitions", ctx do
    event = hd(ctx.rows).payload |> Map.delete("seq")
    valid? = fn key, value -> Schema.valid?(Map.put(event, key, value), @labels) end

    id = fn v ->
      byte_size(v) == 35 and String.starts_with?(v, "ev_") and
        Regex.match?(~r/\A[0-9a-f]{32}\z/, binary_part(v, 3, 32))
    end

    decimal = fn v ->
      byte_size(v) in 1..19 and Regex.match?(~r/\A[1-9][0-9]*\z/, v) and
        String.to_integer(v) <= 9_223_372_036_854_775_807
    end

    utc = fn v ->
      with 27 <- byte_size(v),
           {:ok, %{microsecond: {_, 6}} = at, 0} <- DateTime.from_iso8601(v) do
        DateTime.to_iso8601(at) == v
      else
        _ -> false
      end
    end

    decimals = ~w(1 9 0 01 +1 -1 1_0 1000000000000000000 9223372036854775806
                  9223372036854775807 9223372036854775808 9999999999999999999
                  10000000000000000000) ++ [""]

    dates =
      for y <- ~w(0000 0001 1900 2000 2024 2026 9999),
          m <- ~w(00 01 02 04 12 13),
          d <- ~w(00 01 28 29 30 31 32),
          do: "#{y}-#{m}-#{d}T15:00:01.000000Z"

    times =
      for t <- ~w(00:00:00.000000Z 23:59:59.999999Z 24:00:00.000000Z 23:60:00.000000Z
                  23:59:60.000000Z 15:00:01,000000Z 15:00:01.000000z 15:00:01.0000000
                  15:00:01.0+00:00 15:00:01.00000Z 15:00:01.0000000Z),
          do: "2026-12-13T" <> t

    odd = ["2026-12-13 15:00:01.000000Z", "-2026-12-13T15:00:01.00000Z"]

    for {key, seeds, expected} <- [
          {"event_id", [event["event_id"], "sp_" <> String.duplicate("a", 32)], id},
          {"emitter_seq", decimals, decimal},
          {"at", [event["at"] | dates ++ times ++ odd], utc}
        ],
        seed <- seeds,
        value <- [seed, seed <> "\n" | mutations(seed)] do
      assert {key, value, valid?.(key, value)} == {key, value, expected.(value)}
    end

    for key <- ~w(event_id emitter_seq at), value <- [nil, 1, [], %{}, <<1::4>>] do
      refute valid?.(key, value)
    end
  end

  test "definition handles agree with their regex", ctx do
    {_, point} = Map.pop!(ctx.private["trace"]["point"], "seq")
    labels = %{{"beam.call", "mfa"} => MapSet.new([point["attrs"]["mfa"]])}

    for n <- -1..120, value <- ["d#{n}", "d0#{n}", "D#{n}", "d#{n}\n", "#{n}"] do
      expected = Regex.match?(~r/\Ad([1-9]|1[0-6])\z/, value)
      changed = put_in(point, ["attrs", "definition_id"], value)
      assert {value, Schema.valid?(changed, labels)} == {value, expected}
    end
  end

  test "the byte charge equals the encoded JSON for every escape and value shape", ctx do
    event = ctx.rows |> Enum.at(4) |> Map.fetch!(:payload) |> Map.drop(["seq", "flags"])
    max = 9_223_372_036_854_775_807
    labels = for(c <- 0..0x7F, do: "a" <> <<c>> <> "b") ++ ["é", "\u2028", "😀", ~S("\"), "/"]

    changes =
      Enum.map(labels, &put_in(event, ["attrs", "repo"], &1)) ++
        for(n <- [0, 9, 10, max], do: Map.put(event, "duration_us", n)) ++
        for flags <- [[], ["redacted"], ["redacted", "timing_missing"]],
            do: Map.put(event, "flags", flags)

    empty =
      event |> Map.delete("duration_us") |> Map.merge(%{"kind" => "async.work", "attrs" => %{}})

    empty = Map.merge(empty, %{"phase" => "start", "evidence" => "propagated"})
    connected = hd(ctx.rows).payload |> Map.delete("seq")
    booleans = for value <- [true, false], do: put_in(connected, ["attrs", "connected"], value)
    allowed = Map.put(@labels, {"db.query", "repo"}, MapSet.new(["GoodBase.Repo" | labels]))

    for payload <- [empty | changes ++ booleans] do
      assert {:ok, row} = Event.stage(ctx.selected.epoch, payload, allowed)
      assert row.payload == payload
      assert row.bytes == byte_size(Jason.encode!(Map.put(payload, "seq", "#{max}")))
    end
  end

  defp mutations(value) do
    for at <- 0..(byte_size(value) - 1)//1,
        byte <- [0, ?\n, ?/, ?0, ?9, ?:, ?@, ?A, ?`, ?a, ?f, ?g, 0xFF] do
      binary_part(value, 0, at) <>
        <<byte>> <> binary_part(value, at + 1, byte_size(value) - at - 1)
    end
  end

  test "owner-only points cannot enter EMIT, recent, targeted or window projections", ctx do
    trace = ctx.private["trace"]

    header = %{
      trace_id: trace["trace_id"],
      process_id: trace["process_id"],
      definitions: trace["definitions"]
    }

    {seq, point} = Map.pop!(trace["point"], "seq")
    epoch = ctx.selected.epoch
    assert {:error, :projection} = Event.stage(epoch, point, @labels)
    assert {:error, :projection} = Event.trace(epoch, point, %{header | definitions: %{}})

    assert {:error, :projection} =
             Event.trace(epoch, put_in(point, ["attrs", "trace_seq"], 501), header)

    assert {:error, :projection} = Event.trace(epoch, Map.put(point, "duration_us", 0), header)
    assert {:ok, staged} = Event.trace(epoch, point, header)
    assert {:ok, row} = Event.commit(staged, epoch, String.to_integer(seq))
    assert :hidden = Event.public(row)
    assert row.payload == trace["point"]
    assert row.bytes <= 1024
    assert row.visibility == {:trace, trace["trace_id"]}

    for cut <- [window(ctx), ctx.selected] do
      assert :excluded = Cut.project(%{cut | bounds: %{cut.bounds | through_seq: 103}}, row)
    end
  end

  test "late handoff, queued work, half-open boundaries and zero-grace freeze", ctx do
    job = fixture("late_job")

    base =
      Enum.map(ctx.save["events"], fn e ->
        Map.put(
          e,
          "emitter_seq",
          Map.get(job["emitter_seq_overrides"], e["event_id"], e["emitter_seq"])
        )
      end)

    rows = Enum.map(base ++ job["events"], &commit(&1, ctx.selected.epoch))
    cut = %{ctx.selected | bounds: bounds(job["bounds"])}
    assert seqs(Enum.filter(members(cut, rows), & &1["late"])) == job["late"]

    assert seqs(members(%{window(ctx) | bounds: cut.bounds}, rows)) ==
             ctx.cases["window"] ++ ["103"]

    zero = %{cut | bounds: bounds(Map.merge(job["bounds"], job["zero_grace"]))}
    assert zero.bounds.stop_seq == zero.bounds.through_seq
    assert {:ok, _} = Revision.bind(zero, 90, ctx.save["selected"]["revision"])
    assert seqs(members(zero, rows)) == List.flatten(ctx.cases["selected_pages"]) ++ ["103"]
    delayed = %{cut | bounds: %{cut.bounds | stop_seq: 99}}
    assert {:ok, %{"late" => true}} = Cut.project(delayed, Enum.at(rows, 9))
    first = hd(rows).payload

    for {seq, us} <- [{"90", 1_000_000}, {"91", 999_999}, {"105", 1_700_000}, {"106", 1_500_000}] do
      assert :excluded =
               Cut.project(cut, commit(%{first | "seq" => seq, "mono_us" => us}, cut.epoch))
    end

    at_close = commit(%{first | "mono_us" => 1_200_000}, cut.epoch)
    assert {:ok, %{"late" => true}} = Cut.project(cut, at_close)
    assert :excluded = Cut.project(zero, at_close)
    assert :excluded = Cut.project(window(ctx), at_close)

    for match <- [:armed, :no_match, :target_lost] do
      assert [] = members(%{cut | match: match}, rows)
    end
  end

  test "a node drop consumes no seq and invalidates negatives, unlike a matched empty population",
       ctx do
    drop = ctx.cases["dropped_query"]

    retained =
      ctx.save["events"]
      |> Enum.reject(&(&1["event_id"] == drop["event_id"]))
      |> Enum.with_index(91)
      |> Enum.map(fn {e, n} ->
        commit(%{e | "seq" => Integer.to_string(n)}, ctx.selected.epoch)
      end)

    assert List.last(retained).payload["seq"] == "101"
    assert length(members(%{ctx.selected | bounds: bounds(drop["bounds"])}, retained)) == 6

    assert drop["gap"] == %{
             "family" => "db",
             "scope" => "node",
             "reason" => "ingress_busy",
             "count" => 1,
             "impact" => "possible"
           }

    assert drop["invalidates"] == ~w(db.queries db.total db.repeat)
    empty = ctx.cases["empty"]
    rows = Enum.map(empty["events"], &commit(&1, ctx.selected.epoch))
    complete = members(%{ctx.selected | bounds: bounds(empty["bounds"])}, rows)
    assert Enum.map(complete, & &1["phase"]) == ~w(start point stop)
    assert Enum.map(complete, & &1["emitter_seq"]) == ~w(1 2 3)
    assert seqs(complete) == ~w(91 92 93)
    refute Enum.any?(complete, &(&1["kind"] == "db.query"))
    assert empty["expected"] == %{"db.queries" => 0, "db.total" => 0, "db.repeat" => 0}
  end

  test "sealed revision pins coverage and relevant retention independently of traversal", ctx do
    cut = ctx.selected
    id = ctx.save["selected"]["revision"]
    assert {:error, :observation_open} = Revision.bind(%{cut | state: :draining}, 90, id)
    invalid = %{cut | bounds: %{cut.bounds | seal_us: cut.bounds.close_us, through_seq: 103}}
    assert {:error, :invalid_revision} = Revision.bind(invalid, 0, id)
    assert {:ok, pinned} = Revision.bind(cut, 0, id)
    assert {:ok, ^pinned} = Revision.bind(cut, 90, id)
    assert :ok = Revision.check(pinned, pinned, 90)
    eviction = ctx.cases["eviction"]
    last = String.to_integer(eviction["evicted_through"])
    assert {:error, :snapshot_changed} = Revision.check(pinned, pinned, last)
    assert {:ok, partial} = Revision.bind(cut, last, eviction["fresh_revision"])
    assert partial.id != pinned.id
    assert partial.missing == {91, 94}
    assert :ok = Revision.check(partial, partial, last)
    assert {:error, :snapshot_changed} = Revision.check(pinned, partial, last)
    assert Revision.missing(cut.bounds, 999) == {91, 102}
    loss = %{family: :db, reason: :ingress_busy, scope: :node, count: 1, impact: :possible}

    for changed <- [
          %{cut | selector: :window, match: :window},
          %{cut | bounds: %{cut.bounds | through_seq: 103}},
          %{cut | coverage: %{cut.coverage | trace: :active}},
          %{cut | coverage: %{cut.coverage | policy: "different"}},
          %{cut | coverage: %{cut.coverage | gaps: [loss]}}
        ] do
      assert {:ok, other} = Revision.bind(changed, 90, id)
      assert {:error, :snapshot_changed} = Revision.check(pinned, other, 90)
    end
  end

  test "rollover rejects queued work, old handles, history and pinned joins", ctx do
    epoch = ctx.cases["rollover"]["epoch"]
    row = hd(ctx.rows)

    assert {:ok, staged} =
             Event.stage(ctx.selected.epoch, Map.delete(row.payload, "seq"), @labels)

    assert {:error, :recorder_restarted} = Event.commit(staged, epoch, 1)
    assert {:error, :invalid_sequence} = Event.commit(row, ctx.selected.epoch, 2)
    stale = %{ctx.selected | epoch: epoch}
    assert {:error, :recorder_restarted} = Cut.project(stale, row)
    id = ctx.save["selected"]["revision"]
    assert {:error, :invalid_revision} = Revision.bind(stale, 0, id)
    assert {:ok, old} = Revision.bind(ctx.selected, 0, id)
    assert {:error, :recorder_restarted} = Revision.check(old, %{old | cut: stale}, 0)
  end
end
