defmodule GoodBase.Runtime.Diagnostics.Render.RelationTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Diagnostics.Render.Relation
  alias GoodBase.Runtime.Observation.{Cut, Event, Revision}

  @fixture Path.expand("../../../../fixtures/events/save.json", __DIR__)
  @view "GoodBaseWeb.AccountSettingsLive"
  @labels %{
    {"lv.event", "view"} => MapSet.new([@view]),
    {"lv.event", "event", @view} => MapSet.new(["save"]),
    {"lv.render", "view"} => MapSet.new([@view])
  }

  setup do
    save = @fixture |> File.read!() |> Jason.decode!()
    selected = save["selected"]
    bounds = save["bounds"]

    cut = %Cut{
      runtime_id: save["runtime_id"],
      epoch: save["epoch"],
      observation_id: save["window"],
      selector: :window,
      match: :window,
      state: :sealed,
      bounds: %{
        open_us: bounds["open_us"],
        close_us: bounds["close_us"],
        seal_us: bounds["seal_us"],
        after_seq: String.to_integer(bounds["after_seq"]),
        stop_seq: String.to_integer(bounds["stop_seq"]),
        through_seq: String.to_integer(bounds["through_seq"])
      },
      coverage: %{
        state: :covered,
        enabled: [:lv, :render],
        disabled: [],
        gaps: [],
        limitations: [],
        policy: "local-v1",
        trace: :clear
      }
    }

    {:ok, revision} = Revision.bind(cut, 0, selected["revision"])

    claim = %{
      root_id: selected["root_id"],
      root_event_id: selected["root_event_id"],
      start_us: 1_000_000
    }

    selector = %{view: @view, event: "save", view_id: selected["selector"]["view_id"]}
    target = %{cut | selector: selector, match: claim, observation_id: selected["observation_id"]}
    {:ok, targeted} = Revision.bind(target, 0, selected["revision"])

    rows =
      for event <- save["events"], event["kind"] in ["lv.event", "lv.render"], into: %{} do
        {seq, payload} = Map.pop!(event, "seq")
        {:ok, staged} = Event.stage(cut.epoch, payload, @labels)
        {:ok, row} = Event.commit(staged, cut.epoch, String.to_integer(seq))
        {seq, row}
      end

    %{
      revision: revision,
      targeted: targeted,
      callback: {rows["91"], rows["100"]},
      other: {rows["92"], rows["99"]},
      render: {rows["101"], rows["102"]}
    }
  end

  defp change(row, fields), do: %{row | payload: Map.merge(row.payload, fields)}
  defp both({a, b}, fields), do: {change(a, fields), change(b, fields)}

  test "the saved window has a low-confidence hint only for the selected emitter", ctx do
    assert {:adjacent, :low} = Relation.classify(ctx.revision, ctx.callback, [ctx.render])
    assert :unknown = Relation.classify(ctx.revision, ctx.other, [ctx.render])
    assert :unknown = Relation.classify(ctx.targeted, ctx.callback, [ctx.render])
    assert :none_observed = Relation.classify(ctx.targeted, ctx.callback, [])
    assert :none_observed = Relation.classify(ctx.revision, ctx.callback, [])
  end

  test "only an intact scoped edge proves enclosure, even in a targeted cut", ctx do
    {start, _} = ctx.callback

    {render, terminal} =
      both(ctx.render, %{
        "root_id" => start.payload["root_id"],
        "parent_span_id" => start.payload["span_id"],
        "evidence" => "scoped"
      })

    nested =
      {change(render, %{"emitter_seq" => "3", "mono_us" => 1_040_000}),
       change(terminal, %{"emitter_seq" => "4", "mono_us" => 1_050_000})}

    assert {:proven, :high} = Relation.classify(ctx.targeted, ctx.callback, [nested])
    assert :unknown = Relation.classify(ctx.targeted, ctx.callback, [{render, terminal}])
    conflict = both(nested, %{"parent_span_id" => elem(ctx.other, 0).payload["span_id"]})
    assert :unknown = Relation.classify(ctx.revision, ctx.callback, [conflict])
  end

  test "adjacency uses inclusive monotonic bounds and the immediate next emitter sequence", ctx do
    {render, terminal} = ctx.render

    for {gap, expected} <- [
          {-1, :unknown},
          {0, {:adjacent, :low}},
          {10_000, {:adjacent, :low}},
          {10_001, :unknown}
        ] do
      next = {change(render, %{"mono_us" => 1_180_000 + gap}), terminal}
      assert Relation.classify(ctx.revision, ctx.callback, [next]) == expected
    end

    intervened =
      {change(render, %{"emitter_seq" => "9"}), change(terminal, %{"emitter_seq" => "10"})}

    assert :unknown = Relation.classify(ctx.revision, ctx.callback, [intervened])
    assert :unknown = Relation.classify(ctx.revision, ctx.callback, [ctx.render, intervened])
  end

  test "missing, interrupted, disconnected or conflicting evidence never links by proximity",
       ctx do
    {first, last} = ctx.callback
    {render, terminal} = ctx.render
    other = elem(ctx.other, 0).payload

    for candidate <- [
          {render, nil},
          {nil, terminal},
          {render, %{terminal | epoch: "stale"}},
          {render, change(terminal, %{"span_id" => other["span_id"]})},
          both(ctx.render, %{"flags" => ["context_lost"]}),
          both(ctx.render, %{"view_id" => other["view_id"]}),
          both(ctx.render, %{"emitter_id" => other["emitter_id"]}),
          both(ctx.render, %{"root_id" => first.payload["root_id"]}),
          both(ctx.render, %{"kind" => "lv.component_update"}),
          both(ctx.render, %{"attrs" => %{"view" => @view, "connected" => false}}),
          both(ctx.render, %{
            "attrs" => %{"view" => @view, "connected" => true, "component" => "Card"}
          })
        ] do
      assert :unknown = Relation.classify(ctx.revision, ctx.callback, [candidate])
    end

    for callback <- [{first, nil}, {first, change(last, %{"phase" => "exception"})}] do
      assert :unknown = Relation.classify(ctx.revision, callback, [ctx.render])
    end

    attrs = %{"connected" => true, "view" => @view, "component" => "Card"}
    callback = both(ctx.callback, %{"kind" => "lv.component_event", "attrs" => attrs})

    assert :unknown =
             Relation.classify(ctx.revision, callback, [both(ctx.render, %{"attrs" => attrs})])
  end

  test "loss, missing sources and incomplete scans cannot certify absence or adjacency", ctx do
    revision = ctx.revision

    for rev <- [
          %{ctx.revision | missing: {91, 91}},
          put_in(revision.cut.coverage.state, :partial),
          put_in(revision.cut.coverage.enabled, [:lv]),
          put_in(revision.cut.state, :open)
        ] do
      assert :unknown = Relation.classify(rev, ctx.callback, [])
      assert :unknown = Relation.classify(rev, ctx.callback, [ctx.render])
    end

    assert :unknown = Relation.classify(ctx.revision, ctx.callback, :unknown)
  end
end
