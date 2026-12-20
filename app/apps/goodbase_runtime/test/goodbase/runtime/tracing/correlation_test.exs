defmodule GoodBase.Runtime.Tracing.CorrelationTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Tracing.Manager.Correlation

  @trace %{
    "runtime_id" => "vm",
    "epoch" => "epoch",
    "observation_id" => "obs",
    "view_id" => "view",
    "coverage" => "complete_in_scope"
  }
  @cut %{
    state: :sealed,
    runtime_id: "vm",
    epoch: "epoch",
    observation_id: "obs",
    selector: %{view_id: "view", view: "Settings", event: "save"},
    match: %{root_id: "root", root_event_id: "begin", start_us: 10},
    coverage: %{state: :covered, trace: :active}
  }
  @start %{
    "event_id" => "begin",
    "mono_us" => 10,
    "phase" => "start",
    "span_id" => "span",
    "emitter_id" => "process",
    "emitter_seq" => "9",
    "kind" => "lv.event",
    "view_id" => "view",
    "evidence" => "root",
    "root_id" => "root",
    "attrs" => %{"view" => "Settings", "connected" => true, "event" => "save"}
  }
  @stop %{@start | "event_id" => "end", "phase" => "stop", "mono_us" => 20, "emitter_seq" => "11"}

  defp snapshot(events) do
    %{
      scan_limit: false,
      revision: %{missing: nil, cut: @cut},
      rows: Enum.map(events, &%{payload: &1})
    }
  end

  test "strict occurrence bounds ignore commit timing and other query rows" do
    for phase <- ["stop", "exception"] do
      read = snapshot([@start, %{"kind" => "db.query"}, %{@stop | "phase" => phase}])
      interval = Correlation.match_interval(read, @trace)
      assert Correlation.overlap(interval, 11) == "span"
      assert Correlation.overlap(interval, 19) == "span"
      for time <- [9, 10, 20, 21], do: refute(Correlation.overlap(interval, time))
    end
  end

  test "a partial, mismatched or ambiguous cut supplies no hint" do
    read = snapshot([@start, @stop])

    for path <- ~w(runtime_id epoch observation_id view_id) do
      refute Correlation.match_interval(read, Map.put(@trace, path, "different"))
    end

    for bad <- [
          snapshot([@start]),
          snapshot([@stop]),
          snapshot([@start, @start, @stop]),
          snapshot([@start, %{@stop | "emitter_id" => "other"}]),
          snapshot([@start, %{@stop | "emitter_seq" => "8"}]),
          snapshot([@start, %{@stop | "span_id" => "other"}]),
          snapshot([@start, %{@stop | "view_id" => "other"}]),
          %{read | scan_limit: true},
          put_in(read.revision.missing, {1, 2}),
          put_in(read.revision.cut.coverage.state, :partial),
          put_in(read.revision.cut.coverage.trace, :unknown),
          put_in(read.revision.cut.selector, :window),
          put_in(read.revision.cut.match.root_event_id, "another")
        ],
        do: refute(Correlation.match_interval(bad, @trace))
  end
end
