defmodule GoodBase.Horde.ClusterMonitorTest do
  use ExUnit.Case, async: false

  @moduletag :horde

  import ExUnit.CaptureLog

  alias GoodBase.Horde, as: BaseHorde
  alias GoodBase.Horde.ClusterMonitor

  setup do
    Logger.put_module_level(ClusterMonitor, :info)
    on_exit(fn -> Logger.delete_module_level(ClusterMonitor) end)
  end

  defp attach_node_telemetry(test_pid) do
    handler_id = {:cluster_monitor_test, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler_id,
        BaseHorde.node_events(),
        fn event, measurements, metadata, _config ->
          send(test_pid, {:telemetry_event, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp start_monitor(opts \\ []) do
    start_supervised!(%{
      id: {ClusterMonitor, make_ref()},
      start: {GenServer, :start_link, [ClusterMonitor, opts]}
    })
  end

  describe "trusted_node?/2" do
    test "trusts any node when suffix list is empty" do
      assert ClusterMonitor.trusted_node?(:"app@anything.example", [])
    end

    test "matches node names ending in a configured suffix" do
      suffixes = [".internal", ".fly.dev"]

      assert ClusterMonitor.trusted_node?(:"app@node1.internal", suffixes)
      assert ClusterMonitor.trusted_node?(:"app@node1.fly.dev", suffixes)
      refute ClusterMonitor.trusted_node?(:"app@internal.attacker.com", suffixes)
      refute ClusterMonitor.trusted_node?(:"evil@attacker.com", suffixes)
    end
  end

  describe "node monitoring" do
    test "enforces configured trusted_suffixes when no override is given" do
      original = Application.get_env(:goodbase, BaseHorde)

      on_exit(fn ->
        if is_nil(original),
          do: Application.delete_env(:goodbase, BaseHorde),
          else: Application.put_env(:goodbase, BaseHorde, original)
      end)

      Application.put_env(
        :goodbase,
        BaseHorde,
        Keyword.put(original || [], :trusted_suffixes, [".internal"])
      )

      attach_node_telemetry(self())
      pid = start_monitor()
      node = :"evil@attacker.com"

      log =
        capture_log([level: :warning], fn ->
          send(pid, {:nodeup, node, []})

          assert_receive {:telemetry_event, [:goodbase, :horde, :node, :rejected], %{count: 1},
                          %{node: ^node}}
        end)

      assert log =~ "untrusted node rejected"
    end

    test "accepts node when no suffixes are configured and emits :up telemetry" do
      attach_node_telemetry(self())
      pid = start_monitor(trusted_suffixes: [])
      node = :"app@127.0.0.1"

      log =
        capture_log([level: :info], fn ->
          send(pid, {:nodeup, node, []})

          assert_receive {:telemetry_event, [:goodbase, :horde, :node, :up], %{count: 1},
                          %{node: ^node}}
        end)

      assert log =~ "trusted node joined"
    end

    test "accepts node matching a trusted suffix and emits :up telemetry" do
      attach_node_telemetry(self())
      pid = start_monitor(trusted_suffixes: [".internal", ".fly.dev"])
      node = :"app@node1.internal"

      log =
        capture_log([level: :info], fn ->
          send(pid, {:nodeup, node, []})

          assert_receive {:telemetry_event, [:goodbase, :horde, :node, :up], %{count: 1},
                          %{node: ^node}}
        end)

      assert log =~ "trusted node joined"
    end

    test "rejects untrusted node, logs warning, and emits :rejected telemetry" do
      attach_node_telemetry(self())
      pid = start_monitor(trusted_suffixes: [".internal"])
      node = :"evil@attacker.com"

      log =
        capture_log([level: :warning], fn ->
          send(pid, {:nodeup, node, []})

          assert_receive {:telemetry_event, [:goodbase, :horde, :node, :rejected], %{count: 1},
                          %{node: ^node}}
        end)

      assert log =~ "untrusted node rejected"
    end

    test "logs node departure and emits :down telemetry" do
      attach_node_telemetry(self())
      pid = start_monitor(trusted_suffixes: [])
      node = :"app@node1.internal"

      log =
        capture_log([level: :info], fn ->
          send(pid, {:nodedown, node, []})

          assert_receive {:telemetry_event, [:goodbase, :horde, :node, :down], %{count: 1},
                          %{node: ^node}}
        end)

      assert log =~ "node left"
    end

    test "ignores unexpected messages" do
      attach_node_telemetry(self())
      pid = start_monitor(trusted_suffixes: [])
      node = :"app@node1.internal"

      send(pid, :unexpected)
      send(pid, {:other, :msg})

      capture_log([level: :info], fn ->
        send(pid, {:nodedown, node, []})

        assert_receive {:telemetry_event, [:goodbase, :horde, :node, :down], %{count: 1},
                        %{node: ^node}}
      end)

      assert Process.alive?(pid)
    end
  end
end
