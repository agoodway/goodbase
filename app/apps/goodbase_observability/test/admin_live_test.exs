defmodule GoodBase.ObservabilityWeb.AdminLiveTest do
  use GoodBaseWeb.ConnCase, async: false
  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest
  alias GoodBase.Accounts.Scope
  alias GoodBase.Observability.Reports
  alias GoodBase.ObservabilityWeb.AdminLive
  alias GoodBase.TestEnv

  @start ~U[2026-06-01 12:00:00Z]
  @boundary ~U[2026-06-01 12:30:00Z]
  @stop ~U[2026-06-01 13:00:00Z]

  test "only an explicit operator flag offers the Runtime handoff" do
    before = render_report(report(["v1"]))
    refute before =~ "Investigate in Runtime"
    assert before =~ "Minutes: 60 recorded · 0 not recorded · 0 no collector"

    for value <- [false, nil, "true", 1] do
      advertise(value)
      refute render_report(report(["v1"])) =~ "Investigate in Runtime"
    end

    advertise(true)
    html = render_report(report(["v1"]))

    assert filters(html, 1) ==
             "--operation members.invite --revision 1 --build v1 --from 2026-06-01T12:00:00Z --to 2026-06-01T13:00:00Z"

    panel = html |> LazyHTML.from_fragment() |> LazyHTML.query("#runtime-handoff-1")
    text = LazyHTML.text(panel)

    for expected <- [
          "goodbase runtime operation-examples",
          "--env",
          "--deployment",
          "--reason investigation",
          "captures a unit that runs this operation",
          "not the exact samples"
        ],
        do: assert(text =~ expected)
  end

  test "unknown, unobserved and unavailable builds keep the report without a handoff" do
    advertise(true)
    html = render_report(rollout(["unknown", "v2"]))
    assert filters(html, 1) == nil
    assert filters(html, 2) =~ "--build v2 "
    assert html =~ "Matched minutes: 9"
    assert html =~ "Counts show only observed attempts"

    html = render_report(report(["typo"], 60))
    assert filters(html, 1) == nil
    assert html =~ "No collector of this build wrote anything in this window"

    html = render_report(%{report(["v1"]) | operation: {"orders.checkout", 1}})
    assert filters(html, 1) =~ "--operation orders.checkout --revision 1 --build v1 "
    text = html |> LazyHTML.from_fragment() |> LazyHTML.query("#observations") |> LazyHTML.text()

    assert String.replace(text, ~r/\s+/, " ") =~
             "Every call to orders.checkout revision 1, from any caller"

    html = render_report(%{report(["v1"]) | reports: nil, points: []})
    refute html =~ "Investigate in Runtime"
    assert html =~ "History is unavailable"
  end

  test "each build gets its own window" do
    advertise(true)
    html = render_report(rollout(["v1", "V1"]))

    assert filters(html, 1) ==
             "--operation members.invite --revision 1 --build v1 --from 2026-06-01T12:00:00Z --to 2026-06-01T12:30:00Z"

    assert filters(html, 2) ==
             "--operation members.invite --revision 1 --build V1 --from 2026-06-01T12:30:00Z --to 2026-06-01T13:00:00Z"

    html = render_report(Map.put(report(["v1", "V1"]), :comparison, comparison()))

    assert filters(html, 1) ==
             "--operation members.invite --revision 1 --build v1 --from 2026-06-01T12:00:00Z --to 2026-06-01T13:00:00Z"

    assert filters(html, 2) ==
             "--operation members.invite --revision 1 --build V1 --from 2026-06-01T12:00:00Z --to 2026-06-01T13:00:00Z"
  end

  test "build operands survive the shell unchanged and unsafe labels are never offered" do
    advertise(true)
    window = ["--from", "2026-06-01T12:00:00Z", "--to", "2026-06-01T13:00:00Z"]

    for {build, operands} <- [
          {"Rel_1.2:a@B+c-d", ["--build", "Rel_1.2:a@B+c-d"]},
          {"+v1", ["--build", "+v1"]},
          {"-v1", ["--build=-v1"]},
          {"--from", ["--build=--from"]},
          {String.duplicate("a", 128), ["--build", String.duplicate("a", 128)]}
        ] do
      command = "printf '%s\\n' " <> filters(render_report(report([build])), 1)
      assert {output, 0} = System.cmd("sh", ["-c", command])

      assert String.split(output, "\n", trim: true) ==
               ["--operation", "members.invite", "--revision", "1"] ++ operands ++ window
    end

    for build <- ["", "a b", "a;id", "$(id)", "a'b", "v1\n", "é", String.duplicate("a", 129)] do
      assert filters(render_report(report([build])), 1) == nil
    end
  end

  test "a point with no calls, one not recorded and one without a collector look different" do
    {:ok, empty} = Reports.summarize([])

    minutes =
      &Map.put(empty, :minutes, Map.merge(%{recorded: 0, not_recorded: 0, no_collector: 0}, &1))

    states = [
      {%{recorded: 1}, "No calls", "idle"},
      {%{not_recorded: 1}, "Not recorded", "not_recorded"},
      {%{no_collector: 1}, "No collector", "no_collector"}
    ]

    points =
      for {{counts, _, _}, i} <- Enum.with_index(states) do
        at = DateTime.add(@start, i, :minute)
        reasons = %{0 => [], 1 => [:not_recorded], 2 => [:no_collector]}[i]

        %{
          start: at,
          end: DateTime.add(at, 1, :minute),
          heartbeats: 0,
          reasons: reasons,
          coverage: if(reasons == [], do: :complete, else: :partial),
          reports: %{"v1" => minutes.(counts)}
        }
      end

    data = minutes.(%{recorded: 1, not_recorded: 1, no_collector: 1})
    report = %{report(["v1"]) | points: points, reports: %{"v1" => data}, coverage: :partial}
    doc = report |> render_report() |> LazyHTML.from_fragment()

    cells =
      doc |> LazyHTML.query("#report-points tr td:nth-child(3)") |> Enum.map(&LazyHTML.text/1)

    assert Enum.map(cells, &String.trim/1) == Enum.map(states, &elem(&1, 1))

    marks = doc |> LazyHTML.query("figure [data-state]") |> LazyHTML.attribute("data-state")
    assert marks == Enum.map(states, &elem(&1, 2))

    coverage = doc |> LazyHTML.query("#report-points") |> LazyHTML.text()
    assert coverage =~ "not recorded"
    assert coverage =~ "no collector"

    assert LazyHTML.text(LazyHTML.query(doc, "#minutes-1")) =~
             "1 recorded · 1 not recorded · 1 no collector"
  end

  defp advertise(value),
    do: TestEnv.put_env_on_exit(:goodbase_observability, :runtime_examples, value)

  # The copy button and the visible text must agree.
  defp filters(html, index) do
    doc = LazyHTML.from_fragment(html)
    copied = LazyHTML.query(doc, "#runtime-filters-#{index}-copy")

    case LazyHTML.attribute(copied, "data-copy-value") do
      [] ->
        nil

      [value] ->
        assert doc |> LazyHTML.query("#runtime-filters-#{index} pre") |> LazyHTML.text() == value
        value
    end
  end

  defp render_report(report) do
    scope = %Scope{user: superadmin_fixture()}

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, current_scope: scope, flash: %{}}
    }

    {:ok, socket} = AdminLive.mount(%{}, %{}, socket)
    {:noreply, socket} = AdminLive.handle_params(%{}, nil, socket)
    {:noreply, socket} = AdminLive.handle_async(:report, {:ok, {:ok, report}}, socket)
    render_component(&AdminLive.render/1, socket.assigns)
  end

  defp rollout(builds) do
    Map.merge(report(builds), %{
      boundary: @boundary,
      comparison: comparison(),
      coverage: :partial
    })
  end

  defp report(builds, missing \\ 0) do
    {:ok, empty} = Reports.summarize([])

    data =
      Map.put(empty, :minutes, %{recorded: 60 - missing, not_recorded: 0, no_collector: missing})

    %{
      operation: {"members.invite", 1},
      start: @start,
      end: @stop,
      builds: builds,
      reports: Map.new(builds, &{&1, data}),
      service: :ready,
      coverage: :complete,
      last_heartbeat: nil,
      retention: nil,
      point_minutes: 1,
      points: [],
      gaps: []
    }
  end

  defp comparison do
    {:ok, empty} = Reports.summarize([])

    %{
      minutes: 9,
      left: empty,
      right: empty,
      reason: :low_volume,
      failure_delta: nil,
      p95_delta_us: nil
    }
  end
end
