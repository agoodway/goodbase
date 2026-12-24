defmodule GoodBase.Issues.HeartbeatMonitorTest do
  use ExUnit.Case, async: false

  alias GoodBase.Issues.HeartbeatMonitor.{Config, HealthCheck, Sanitize, Watcher}
  alias GoodBase.Issues.TestHeartbeatWorker

  setup context do
    Req.Test.set_req_test_to_shared(context)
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

  describe "HeartbeatMonitor.Config" do
    test "filters disabled/invalid monitors, enforces MFA allowlist, clamps interval, and deduplicates" do
      Application.put_env(:goodbase_issues, :heartbeat_allowed_mfa_modules, [TestHeartbeatWorker])

      Application.put_env(:goodbase_issues, :heartbeat_monitors, [
        [
          name: :disabled,
          enabled: false,
          target: :a,
          heartbeat_token: "t",
          check: :process_alive
        ],
        [name: :missing_token, enabled: true, target: :a, check: :process_alive],
        [
          name: :bad_mfa,
          enabled: true,
          target: :a,
          heartbeat_token: "t",
          check: {:mfa, Enum, :count, [[]]}
        ],
        [
          name: :valid_one,
          enabled: true,
          target: :worker_a,
          heartbeat_token: "tok-1",
          check: :process_alive,
          interval_ms: 1_000
        ],
        [
          name: :valid_one,
          enabled: true,
          target: :worker_dup,
          heartbeat_token: "tok-dup",
          check: :process_alive
        ],
        [
          name: :valid_mfa,
          enabled: true,
          target: :worker_b,
          heartbeat_token: "tok-2",
          check: {:mfa, TestHeartbeatWorker, :healthy_mfa, []}
        ]
      ])

      configs = Config.read()
      assert Enum.map(configs, & &1.name) == [:valid_one, :valid_mfa]
      assert hd(configs).interval_ms == 30_000
      assert hd(configs).target == :worker_a
    end
  end

  describe "HeartbeatMonitor.Sanitize" do
    test "bounds long values to 200 characters" do
      long = String.duplicate("x", 500)
      assert String.length(Sanitize.sanitize(long)) == 200
      assert Sanitize.sanitize(:ok) == "ok"
      assert Sanitize.sanitize(42) == "42"
    end
  end

  describe "HeartbeatMonitor.HealthCheck" do
    test "executes :process_alive, {:call, msg}, and {:mfa, ...} checks" do
      pid =
        start_supervised!(
          Supervisor.child_spec({TestHeartbeatWorker, name: :hb_healthy_worker, reply: :ok},
            id: :hb_healthy_worker
          )
        )

      bad_pid =
        start_supervised!(
          Supervisor.child_spec(
            {TestHeartbeatWorker, name: :hb_bad_worker, reply: {:error, :nope}},
            id: :hb_bad_worker
          )
        )

      assert {:ok, :healthy} == HealthCheck.execute(%{check: :process_alive, target: pid})

      assert {:ok, :healthy} ==
               HealthCheck.execute(%{check: :process_alive, target: :hb_healthy_worker})

      assert {:error, %{reason: "process_not_found"}} =
               HealthCheck.execute(%{check: :process_alive, target: :nonexistent_hb_proc})

      assert {:ok, :healthy} ==
               HealthCheck.execute(%{check: {:call, :ping}, target: pid, timeout_ms: 500})

      assert {:error, %{reason: "unhealthy_reply"}} =
               HealthCheck.execute(%{check: {:call, :ping}, target: bad_pid, timeout_ms: 500})

      assert {:error, %{reason: "timeout"}} =
               HealthCheck.execute(%{check: {:call, :hang}, target: pid, timeout_ms: 50})

      assert {:ok, :healthy} ==
               HealthCheck.execute(%{
                 check: {:mfa, TestHeartbeatWorker, :healthy_mfa, []},
                 timeout_ms: 500
               })

      assert {:error, %{reason: "db_down"}} =
               HealthCheck.execute(%{
                 check: {:mfa, TestHeartbeatWorker, :unhealthy_mfa, []},
                 timeout_ms: 500
               })

      assert {:error, %{reason: "timeout"}} =
               HealthCheck.execute(%{
                 check: {:mfa, TestHeartbeatWorker, :slow_mfa, []},
                 timeout_ms: 50
               })
    end
  end

  describe "HeartbeatMonitor.Watcher" do
    test "sends success and failure pings to GoodIssues Cloud" do
      test_pid = self()

      Req.Test.stub(GoodBase.Issues.HeartbeatStub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:hb_req, conn.method, conn.request_path, Jason.decode!(body)})
        Req.Test.json(conn, %{"status" => "ok"})
      end)

      Application.put_env(:goodbase_issues, :cloud_enabled, true)
      Application.put_env(:goodbase_issues, :api_url, "https://goodissues.test")
      Application.put_env(:goodbase_issues, :api_key, "sk_test_123")
      Application.put_env(:goodbase_issues, :project_id, "proj-1")

      Application.put_env(:goodbase_issues, :req_options,
        plug: {Req.Test, GoodBase.Issues.HeartbeatStub}
      )

      start_supervised!(
        Supervisor.child_spec({TestHeartbeatWorker, name: :hb_watcher_target, reply: :ok},
          id: :hb_watcher_target
        )
      )

      watcher =
        start_supervised!(
          {Watcher,
           %{
             name: :worker_check,
             target: :hb_watcher_target,
             heartbeat_token: "hb-tok-1",
             check: :process_alive,
             interval_ms: 60_000,
             timeout_ms: 500,
             metadata: %{env: "test"}
           }}
        )

      send(watcher, :check)

      assert_receive {:hb_req, "POST", "/api/v1/projects/proj-1/heartbeats/hb-tok-1/ping", body},
                     1_000

      assert body["monitor_name"] == "worker_check"
      assert body["env"] == "test"

      # Stop the monitored worker and trigger a failure ping
      assert :ok = stop_supervised!(:hb_watcher_target)

      send(watcher, :check)

      assert_receive {:hb_req, "POST", "/api/v1/projects/proj-1/heartbeats/hb-tok-1/ping/fail",
                      fail_body},
                     1_000

      assert fail_body["monitor_name"] == "worker_check"
      assert fail_body["failure"]["reason"] == "process_not_found"
    end
  end
end
