defmodule GoodBase.Issues.SystemMonitorTest do
  use ExUnit.Case, async: false

  alias GoodBase.Issues.SystemMonitor
  alias GoodBase.Issues.SystemMonitor.{Collectors, Config}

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

  describe "SystemMonitor.Config" do
    test "defaults to disabled and enforces minimums and valid severities" do
      Application.delete_env(:goodbase_issues, :system_monitor)
      cfg = Config.read()

      assert cfg.enabled == false
      assert cfg.poll_interval_ms == 30_000
      assert cfg.severity == "warning"
      assert cfg.reopen_window_hours == 24
      assert Config.enabled_metrics(cfg) == []
      refute Config.needs_os_mon?(cfg)

      Application.put_env(:goodbase_issues, :system_monitor,
        enabled: true,
        poll_interval_ms: 500,
        severity: "invalid",
        reopen_window_hours: 99_999,
        process_count: 500,
        memory_total_mb: -10,
        cpu_percent: 85
      )

      cfg2 = Config.read()
      assert cfg2.enabled == true
      assert cfg2.poll_interval_ms == 10_000
      assert cfg2.severity == "warning"
      assert cfg2.reopen_window_hours == 8_760
      assert Config.enabled_metrics(cfg2) == [cpu_percent: 85, process_count: 500]
      assert Config.needs_os_mon?(cfg2)
    end
  end

  describe "SystemMonitor.Collectors" do
    test "collects all BEAM-native metrics" do
      for key <- [
            :memory_total_mb,
            :memory_processes_mb,
            :process_count,
            :atom_count,
            :port_count,
            :run_queue_length
          ] do
        assert Collectors.available?(key)
        assert {:ok, value} = Collectors.collect(key)
        assert is_number(value) and value >= 0
      end
    end

    test "prefers available_memory or free+cache+buffers on Linux to avoid page-cache false positives" do
      assert {:ok, %{system_memory_percent: mem_pct, swap_percent: swap_pct}} =
               Collectors.compute_memory_percents(
                 total_memory: 1_000,
                 free_memory: 50,
                 available_memory: 700,
                 total_swap: 200,
                 free_swap: 150
               )

      assert_in_delta mem_pct, 30.0, 0.01
      assert_in_delta swap_pct, 25.0, 0.01

      assert {:ok, %{system_memory_percent: fallback_pct}} =
               Collectors.compute_memory_percents(
                 total_memory: 1_000,
                 free_memory: 100,
                 buffered_memory: 150,
                 cached_memory: 350
               )

      assert_in_delta fallback_pct, 40.0, 0.01
    end
  end

  describe "SystemMonitor GenServer" do
    test "ignores start when cloud config is disabled" do
      Application.put_env(:goodbase_issues, :cloud_enabled, false)

      monitor_config = %{
        enabled: true,
        poll_interval_ms: 60_000,
        severity: "warning",
        reopen_window_hours: 24,
        initial_delay_ms: 60_000,
        metrics: %{process_count: 1}
      }

      assert :ignore ==
               SystemMonitor.start_link(
                 name: :test_system_monitor_disabled,
                 monitor_config: monitor_config
               )
    end

    test "reports breach, deduplicates while breached, and resolves on recovery" do
      test_pid = self()

      Req.Test.stub(GoodBase.Issues.SysMonStub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:sysmon_req, conn.method, conn.request_path, body})

        case {conn.method, conn.request_path} do
          {"POST", "/api/v1/incidents"} ->
            Req.Test.json(conn, %{"data" => %{"id" => "sys-inc-1"}})

          {"POST", "/api/v1/incidents/sys-inc-1/resolve"} ->
            Req.Test.json(conn, %{"data" => %{"id" => "sys-inc-1", "status" => "resolved"}})
        end
      end)

      Application.put_env(:goodbase_issues, :cloud_enabled, true)
      Application.put_env(:goodbase_issues, :async, false)
      Application.put_env(:goodbase_issues, :api_url, "https://goodissues.test")
      Application.put_env(:goodbase_issues, :api_key, "sk_test_123")
      Application.put_env(:goodbase_issues, :project_id, "proj-1")

      Application.put_env(:goodbase_issues, :req_options,
        plug: {Req.Test, GoodBase.Issues.SysMonStub}
      )

      threshold = :erlang.system_info(:process_count) + 30

      monitor_config = %{
        enabled: true,
        poll_interval_ms: 60_000,
        severity: "warning",
        reopen_window_hours: 24,
        initial_delay_ms: 60_000,
        metrics: %{process_count: threshold}
      }

      pid =
        start_supervised!(
          {SystemMonitor,
           name: :test_system_monitor,
           monitor_config: monitor_config,
           hostname_fun: fn -> {:ok, ~c"web-01"} end}
        )

      assert :ok == GenServer.call(pid, :health)

      # Spawn processes to exceed the process_count threshold and open an incident
      spawners = spawn_waiters(80)
      on_exit(fn -> Enum.each(spawners, &send(&1, :stop)) end)

      send(pid, :poll)
      assert :ok == GenServer.call(pid, :health)

      assert_receive {:sysmon_req, "POST", "/api/v1/incidents", raw_body}
      decoded = Jason.decode!(raw_body)
      assert decoded["fingerprint"] == "system_process_count_threshold_web-01"
      assert decoded["source"] == "system_monitor"

      # Second poll while still breached must not duplicate the incident
      send(pid, :poll)
      assert :ok == GenServer.call(pid, :health)
      refute_receive {:sysmon_req, "POST", "/api/v1/incidents", _}

      # Stop the extra processes to drop below threshold -> auto-resolves
      stop_waiters(spawners)

      send(pid, :poll)
      assert :ok == GenServer.call(pid, :health)

      assert_receive {:sysmon_req, "POST", "/api/v1/incidents/sys-inc-1/resolve", _}

      # Subsequent poll after recovery does not re-resolve
      send(pid, :poll)
      assert :ok == GenServer.call(pid, :health)
      refute_receive {:sysmon_req, "POST", "/api/v1/incidents/sys-inc-1/resolve", _}

      # Toggling cloud_enabled off stops further incident reporting on subsequent breaches
      Application.put_env(:goodbase_issues, :cloud_enabled, false)

      spawners_after = spawn_waiters(80)
      on_exit(fn -> Enum.each(spawners_after, &send(&1, :stop)) end)

      send(pid, :poll)
      assert :ok == GenServer.call(pid, :health)
      refute_receive {:sysmon_req, "POST", "/api/v1/incidents", _}
    end
  end

  defp spawn_waiters(count) do
    for _ <- 1..count do
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)
    end
  end

  defp stop_waiters(pids) do
    refs =
      for pid <- pids do
        ref = Process.monitor(pid)
        send(pid, :stop)
        {pid, ref}
      end

    for {pid, ref} <- refs do
      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      after
        1_000 -> Process.demonitor(ref, [:flush])
      end
    end
  end
end
