defmodule GoodBase.Issues.WorkloadsTest do
  use GoodBase.DataCase, async: false

  import GoodBase.TestEnv, only: [put_env_on_exit: 3]

  alias GoodBase.Issues
  alias GoodBase.Issues.{CloudIPBlocker, LocalWriter, NetworkScanner, Retention, SystemMonitor}

  setup do
    on_exit(&Issues.Supervisor.sync/0)
    put_env_on_exit(:goodbase, :selected_workloads, MapSet.new())
    put_env_on_exit(:goodbase_issues, :api_url, "https://issues.example.test")
    put_env_on_exit(:goodbase_issues, :api_key, "gi_test_key")
    put_env_on_exit(:goodbase_issues, :project_id, "proj_test")
    :ok
  end

  test "none preserves reporting and local diagnostics on settings changes" do
    select("none")
    put_env_on_exit(:goodbase_issues, :local_enabled, true)
    Issues.Supervisor.sync()
    refute Process.whereis(Retention)
    assert :ok = Issues.report_message("producer error")
    assert :ok = LocalWriter.flush()
    assert [_error] = Issues.list_errors()

    put_env_on_exit(:goodbase_issues, :cloud_enabled, true)
    put_env_on_exit(:goodbase_issues, :system_monitor, enabled: true, process_count: 10_000)
    put_env_on_exit(:goodbase_issues, :network_scanner, enabled: true)
    put_env_on_exit(:goodbase_issues, :cloud_ip_blocker, enabled: true)

    put_env_on_exit(:goodbase_issues, :heartbeat_monitors, [
      [
        enabled: true,
        name: :writer,
        target: LocalWriter,
        check: :process_alive,
        heartbeat_token: "test"
      ]
    ])

    assert :yes = :global.register_name(CloudIPBlocker, self())
    Issues.Supervisor.sync()
    assert_receive {:"$gen_cast", {:sync_node, node_name}}
    assert node_name == node()
    refute Process.whereis(CloudIPBlocker)
    assert Process.whereis(SystemMonitor)
    assert Process.whereis(NetworkScanner)

    assert List.keymember?(
             Supervisor.which_children(Issues.Supervisor),
             {:heartbeat_watcher, :writer},
             0
           )
  end

  test "boot selects shared workers independently without overriding feature switches" do
    put_env_on_exit(:goodbase_issues, :cloud_enabled, true)
    select("all")
    disabled = children()
    refute Retention in disabled
    refute CloudIPBlocker in disabled
    refute SystemMonitor in disabled
    refute NetworkScanner in disabled

    put_env_on_exit(:goodbase_issues, :local_enabled, true)
    put_env_on_exit(:goodbase_issues, :cloud_ip_blocker, enabled: true)

    for {selector, expected} <- [
          {"none", []},
          {"goodbase_issues:retention", [Retention]},
          {"goodbase_issues:cloud_ip_blocker", [CloudIPBlocker]},
          {"goodbase_issues", [Retention, CloudIPBlocker]},
          {"all", [Retention, CloudIPBlocker]}
        ] do
      select(selector)
      ids = children()
      assert LocalWriter in ids
      assert Issues.CloudForwarder in ids
      assert Issues.TelemetryCapture in ids
      assert Enum.filter([Retention, CloudIPBlocker], &(&1 in ids)) == expected
    end
  end

  defp select(selector) do
    put_env_on_exit(:goodbase, :workload_selector, selector)
    GoodBase.Workloads.configure!()
  end

  defp children do
    {:ok, {_flags, specs}} = Issues.Supervisor.init([])
    Enum.map(specs, & &1.id)
  end
end
