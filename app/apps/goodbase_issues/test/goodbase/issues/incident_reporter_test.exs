defmodule GoodBase.Issues.IncidentReporterTest do
  use ExUnit.Case, async: false

  require OpenTelemetry.Tracer, as: Tracer

  alias GoodBase.Issues.IncidentReporter
  alias GoodBase.Issues.Otel.TraceId

  setup do
    original = Application.get_all_env(:goodbase_issues)

    on_exit(fn ->
      for {key, _val} <- Application.get_all_env(:goodbase_issues) do
        Application.delete_env(:goodbase_issues, key)
      end

      for {key, val} <- original do
        Application.put_env(:goodbase_issues, key, val)
      end
    end)

    :ok
  end

  defp test_client(stub_name) do
    GoodissuesEx.client(
      base_url: "https://goodissues.test",
      api_key: "sk_test_123",
      req_options: [retry: false, plug: {Req.Test, stub_name}]
    )
  end

  test "creates and resolves incidents synchronously and injects active trace_id" do
    test_pid = self()

    Req.Test.stub(GoodBase.Issues.IncidentSyncStub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:req, conn.method, conn.request_path, body})

      case {conn.method, conn.request_path} do
        {"POST", "/api/v1/incidents"} ->
          Req.Test.json(conn, %{"data" => %{"id" => "inc-42"}})

        {"POST", "/api/v1/incidents/inc-42/resolve"} ->
          Req.Test.json(conn, %{"data" => %{"id" => "inc-42", "status" => "resolved"}})
      end
    end)

    client = test_client(GoodBase.Issues.IncidentSyncStub)

    {result, active_trace_id} =
      Tracer.with_span "issues.incident.sync" do
        tid = TraceId.from_span_context()

        res =
          IncidentReporter.create_incident(
            client,
            %{project_id: "proj-1", title: "High CPU", severity: "warning"},
            async: false
          )

        {res, tid}
      end

    assert {:ok, "inc-42"} = IncidentReporter.extract_incident_id(result)

    assert_receive {:req, "POST", "/api/v1/incidents", raw_body}
    decoded = Jason.decode!(raw_body)
    assert decoded["trace_id"] == active_trace_id

    active = %{"cpu" => "inc-42"}

    updated =
      IncidentReporter.resolve_active_incident(client, active, "cpu", "inc-42", async: false)

    assert updated == %{}
    assert_receive {:req, "POST", "/api/v1/incidents/inc-42/resolve", _body}
  end

  test "dispatches asynchronously and notifies caller with {:incident_result, key, result}" do
    Req.Test.stub(GoodBase.Issues.IncidentAsyncStub, fn conn ->
      Req.Test.json(conn, %{"data" => %{"id" => "inc-async-1"}})
    end)

    client = test_client(GoodBase.Issues.IncidentAsyncStub)

    assert {:ok, pid} =
             IncidentReporter.create_incident(
               client,
               %{project_id: "proj-1", title: "Disk full", severity: "critical"},
               notify: self(),
               key: :disk
             )

    assert is_pid(pid)
    assert_receive {:incident_result, :disk, result}, 1_000
    assert {:ok, "inc-async-1"} = IncidentReporter.extract_incident_id(result)

    active = IncidentReporter.apply_incident_result(%{}, :disk, result, "test")
    assert active == %{disk: "inc-async-1"}

    assert IncidentReporter.apply_incident_result(active, {:resolve, :disk}, {:ok, %{}}, "test") ==
             %{}
  end

  test "drops async calls when max_in_flight tasks are already running" do
    Application.put_env(:goodbase_issues, :cloud_max_in_flight, 1)
    gate = self()

    {:ok, blocker} =
      Task.Supervisor.start_child(GoodBase.Issues.TaskSupervisor, fn ->
        send(gate, :blocker_ready)
        receive do: (:release -> :ok)
      end)

    assert_receive :blocker_ready

    Req.Test.stub(GoodBase.Issues.IncidentCapStub, fn conn ->
      Req.Test.json(conn, %{"data" => %{"id" => "should-not-run"}})
    end)

    client = test_client(GoodBase.Issues.IncidentCapStub)
    assert :dropped == IncidentReporter.create_incident(client, %{project_id: "p", title: "t"})

    send(blocker, :release)
    ref = Process.monitor(blocker)
    assert_receive {:DOWN, ^ref, :process, ^blocker, :normal}
  end
end
