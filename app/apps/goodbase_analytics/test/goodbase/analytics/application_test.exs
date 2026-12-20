defmodule GoodBase.Analytics.ApplicationTest do
  use GoodBaseWeb.ConnCase, async: false

  alias GoodBase.{Analytics, TestEnv, Workloads}
  alias PgFlow.WorkerSupervisor

  setup do
    on_exit(&restart_analytics/0)
    TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: GoodBase.Repo, signal_strategy: :polling)
    TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new())
    TestEnv.put_env_on_exit(:pgflow, :repo, GoodBase.Repo)
  end

  test "a producer records beacon events without a local executor", %{conn: conn} do
    TestEnv.put_env_on_exit(:goodbase, :workload_selector, "none")
    Workloads.configure!()
    assert GoodBase.PgFlow.children() == []
    restart_analytics()
    assert Supervisor.which_children(Analytics.Supervisor) == []

    url = "https://app.test/#{Ecto.UUID.generate()}"

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/ga/t/event", Jason.encode!(%{event_type: "pageview", url: url}))

    assert json_response(conn, 200) == %{"status" => "ok"}
    events = GoodAnalytics.list_events(Analytics.app_workspace_id())
    assert Enum.count(events, &(&1.url == url)) == 1
  end

  test "Analytics alone starts one worker per flow and reuses them after restart" do
    TestEnv.put_env_on_exit(:goodbase, :workload_selector, "goodbase_analytics")
    Workloads.configure!()
    [executor] = GoodBase.PgFlow.children()

    for key <- [{PgFlow, :repo}, {PgFlow, :config}] do
      case :persistent_term.get(key, :missing) do
        :missing -> on_exit(fn -> :persistent_term.erase(key) end)
        value -> on_exit(fn -> :persistent_term.put(key, value) end)
      end
    end

    start_supervised!(executor)
    restart_analytics()
    workers = flow_workers()
    restart_analytics()
    assert flow_workers() == workers
  end

  defp restart_analytics do
    :ok = Application.stop(:goodbase_analytics)
    :ok = Application.start(:goodbase_analytics)
  end

  defp flow_workers do
    for {:flow_workers, pid, _, _} <- Supervisor.which_children(Analytics.Supervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
      assert reason in [:normal, :noproc]
    end

    assert %{active: 4} = DynamicSupervisor.count_children(WorkerSupervisor)

    for flow <- [
          GoodAnalytics.Flows.CreatePartitions,
          GoodAnalytics.Flows.ConnectorPlanning,
          GoodAnalytics.Flows.ConnectorDelivery,
          GoodAnalytics.Flows.ConnectorReconciliation
        ] do
      pid = WorkerSupervisor.find_worker(flow)
      assert is_pid(pid)
      pid
    end
  end
end
