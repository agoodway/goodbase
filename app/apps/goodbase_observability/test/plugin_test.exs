defmodule GoodBase.Observability.PluginTest do
  use GoodBaseWeb.ConnCase, async: false
  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest
  alias GoodBase.{Accounts, Hooks, Plugins}
  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Instrumentation
  alias GoodBase.Observability
  alias GoodBase.Observability.{Metrics, Plugin, Reports, Storage}
  alias GoodBase.ObservabilityWeb.AdminLive
  alias GoodBase.Plugins.{Catalog, Runtime}
  alias GoodBase.TestEnv
  alias GoodBase.Workloads.Source
  alias GoodBaseWeb.Telemetry
  alias Phoenix.LiveDashboard.TelemetryListener

  @record %{
    id: "goodbase.observability",
    app: :goodbase_observability,
    entry: Plugin,
    activation: :installation,
    grants: [],
    placements: %{"metrics" => :web},
    allowed_kinds: [:workload_source, :runtime, :admin_router, :admin_navigation]
  }

  test "selection alone starts nothing, and disabling either switch leaves metrics unregistered" do
    refute Process.whereis(Observability)
    refute Metrics in Telemetry.registered_metrics()

    assert [goodbase_observability: :retention] =
             Source.declarations!(:goodbase_observability, Plugin)

    for {enabled, telemetry} <- [{false, true}, {true, false}] do
      start_runtime(enabled, telemetry)
      refute Metrics in Telemetry.registered_metrics()
      stop_supervised!(Runtime)
    end
  end

  test "LiveDashboard counts supported terminal events exactly once" do
    start_runtime(true, true)
    metrics = Enum.filter(Telemetry.metrics(), &(&1 in Metrics.metrics()))
    start_supervised!({TelemetryListener, {self(), metrics}})

    Instrumentation.operation(nil, "members.invite", fn -> :ok end)
    assert_received {:telemetry, [{0, "members.invite 1 success", 1, _}]}

    cancelled = [classify: fn _ -> :cancelled end]
    Instrumentation.operation(nil, "members.invite", cancelled, fn -> :ok end)
    assert_received {:telemetry, [{0, "members.invite 1 cancelled", 1, _}]}

    assert_raise RuntimeError, fn ->
      Instrumentation.operation(nil, "members.invite", fn -> raise "failure" end)
    end

    assert_received {:telemetry, [{1, "members.invite 1 exception", 1, _}]}
    scope = %Scope{impersonator: %User{}}
    Instrumentation.operation(scope, "members.invite", fn -> :ok end)
    Instrumentation.operation(nil, "members.invite", [revision: 2], fn -> :ok end)
    Instrumentation.operation(nil, "orders.refund", fn -> :ok end)
    refute_received {:telemetry, [_ | _]}
  end

  test "one admitted node owner cleans up on restart" do
    for _ <- 1..2 do
      start_runtime(true, true)
      assert Enum.count(Telemetry.registered_metrics(), &(&1 == Metrics)) == 1
      stop_supervised!(Runtime)
      refute Metrics in Telemetry.registered_metrics()
    end
  end

  test "installation gates the report and an idle page terminates on demotion", %{conn: conn} do
    path = "/admin/observability"
    admin = superadmin_fixture()
    session = log_in_user(conn, admin)
    assert get(session, path).status == 404

    install_plugin()
    assert_error_sent(404, fn -> get(log_in_user(conn, user_fixture()), path) end)
    assert {:ok, view, _} = live(session, path)
    render_async(view)
    assert has_element?(view, "#admin-nav-observability")
    assert has_element?(view, "#units-link[href='/admin/units']")
    assert has_element?(view, "#report-status[role=status] #report-health", "disabled")
    refute has_element?(view, "#observations")
    view |> form("#report-options", report: %{minutes: 10_081}) |> render_submit()
    render_async(view)
    assert has_element?(view, "#report-status #report-error")
    render_patch(view, path)
    render_async(view)
    view |> element("#refresh-report") |> render_click()
    render_async(view)
    assert has_element?(view, "#report-health")
    assert {:ok, _} = Accounts.set_superadmin(admin, false)
    send(view.pid, :check_access)
    assert_redirect(view, "/dashboard")
  end

  test "only connected reports read storage and superseded reads cannot publish", %{conn: conn} do
    install_plugin()
    admin = superadmin_fixture()
    path = "/admin/observability"
    # Hold the storage lookup so we can change parameters and access mid-read.
    Process.register(self(), Storage)
    conn = get(log_in_user(conn, admin), path)
    refute_received {:"$gen_call", _, :repo}
    assert {:ok, view, _} = live(conn)
    assert_receive {:"$gen_call", {pid, _}, :repo}, 1000
    assert has_element?(view, "#report-status[role=status]", "Loading")
    monitor = Process.monitor(pid)
    render_patch(view, path <> "?build[]=bad")
    assert_receive {:DOWN, ^monitor, :process, ^pid, {:shutdown, :cancel}}
    render_async(view)
    assert has_element?(view, "#report-error")
    refute has_element?(view, "#report-health")

    render_patch(view, path)
    assert_receive {:"$gen_call", from, :repo}, 1000
    assert {:ok, _} = Accounts.set_superadmin(admin, false)
    GenServer.reply(from, nil)
    assert_redirect(view, "/dashboard")
  end

  test "malformed URL and form options never fall back to the default report", %{conn: conn} do
    install_plugin()
    path = "/admin/observability"
    assert {:ok, view, _} = live(log_in_user(conn, superadmin_fixture()), path <> "?at[x]=1")
    assert has_element?(view, "#report-error")

    for query <- ["minutes[]=10", "mode[]=single", "other[x]=a", "at=bad", "minutes=1x"] do
      render_patch(view, path <> "?" <> query)
      render_async(view)
      assert has_element?(view, "#report-error")
      refute has_element?(view, "#report-health")
    end

    for report <- ["bad", %{build: ["bad"]}, %{minutes: %{bad: "1"}}] do
      render_patch(view, path)
      render_async(view)
      assert has_element?(view, "#report-health")
      render_submit(view, "apply", %{report: report})
      render_async(view)
      assert has_element?(view, "#report-error")
      refute has_element?(view, "#report-health")
    end
  end

  test "interval disclosure distinguishes missing observations from zero and pages exact UTC gaps" do
    start = ~U[2026-06-01 12:00:00Z]
    {:ok, empty} = Reports.summarize([])
    idle = Map.put(empty, :minutes, %{recorded: 1, not_recorded: 0, no_collector: 0})

    reports = %{
      "old" => idle,
      "new" => %{idle | minutes: %{idle.minutes | recorded: 0, no_collector: 1}}
    }

    gaps =
      for i <- 0..20 do
        at = DateTime.add(start, 2 * i, :minute)
        %{start: at, end: DateTime.add(at, 1, :minute), reasons: [:missing_node, :loss]}
      end

    points = Enum.map(gaps, &Map.merge(&1, %{reports: reports, coverage: :partial}))

    comparison = %{
      minutes: 9,
      left: idle,
      right: idle,
      reason: nil,
      failure_delta: 0.0,
      p95_delta_us: 25
    }

    report = %{
      operation: {"members.invite", 1},
      start: start,
      end: DateTime.add(start, 60, :minute),
      boundary: DateTime.add(start, 30, :minute),
      reports: reports,
      builds: ~w(old new),
      comparison: comparison,
      service: :ready,
      coverage: :partial,
      last_heartbeat: nil,
      retention: nil,
      point_minutes: 1,
      points: points,
      gaps: gaps
    }

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, current_scope: %Scope{user: superadmin_fixture()}, flash: %{}}
    }

    {:ok, socket} = AdminLive.mount(%{}, %{}, socket)
    {:noreply, socket} = AdminLive.handle_params(%{}, nil, socket)
    {:noreply, socket} = AdminLive.handle_async(:report, {:ok, {:ok, report}}, socket)
    doc = report_doc(socket)

    assert content(doc, "#comparison") =~ "p95 histogram upper bounds: 25 µs"
    assert content(doc, "#observations") =~ "9 matched minutes, 21 excluded"
    assert content(doc, "#report-details details summary") =~ "Coverage gaps"
    assert content(doc, "#report-points tr:first-child td:nth-child(3)") == "No calls"
    assert content(doc, "#report-points tr:first-child") =~ "No collector"
    refute content(doc, "#report-gaps") =~ "12:40 UTC"

    {:noreply, socket} =
      AdminLive.handle_event("page", %{"table" => "gaps", "step" => "next"}, socket)

    last = content(report_doc(socket), "#report-gaps")
    assert last =~ "2026-06-01 12:40 UTC"
    assert last =~ "2026-06-01 12:41 UTC"
    assert last =~ "missing node, data loss"
  end

  defp report_doc(socket) do
    render_component(&AdminLive.render/1, socket.assigns) |> LazyHTML.from_fragment()
  end

  defp content(doc, selector),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  defp install_plugin do
    old = Hooks.runtime()

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Plugins.Reconciler.repair()
    end)

    validators = Application.fetch_env!(:goodbase, Plugins)[:registration_validators]

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [@record],
      registration_validators: validators
    )

    Hooks.validate!()
    assert {:ok, %{"goodbase.observability" => :active}} = Plugins.Host.sync()
  end

  defp start_runtime(enabled, telemetry) do
    TestEnv.put_env_on_exit(:goodbase_observability, Observability, enabled: enabled)
    TestEnv.put_env_on_exit(:goodbase_web, Telemetry, enabled: telemetry)
    catalog = Catalog.build!([@record], GoodBase.Hooks.Catalog.index!([]))
    sup = start_supervised!({Runtime, name: __MODULE__, placement: :web, catalog: catalog})
    [{_, owner, _, _}] = Supervisor.which_children(sup)
    _ = :sys.get_state(owner)
    assert Process.whereis(Observability)
  end
end
