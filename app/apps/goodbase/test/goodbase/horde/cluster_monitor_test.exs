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

  describe "init/1" do
    test "initializes state with configured trusted_suffixes" do
      assert {:ok, %{trusted_suffixes: suffixes}} = ClusterMonitor.init([])
      assert is_list(suffixes)
    end

    test "accepts explicit trusted_suffixes override" do
      assert {:ok, %{trusted_suffixes: [".internal"]}} =
               ClusterMonitor.init(trusted_suffixes: [".internal"])
    end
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

  describe "handle_info/2" do
    test "accepts node when no suffixes are configured and emits :up telemetry" do
      attach_node_telemetry(self())
      state = %{trusted_suffixes: []}
      node = :"app@127.0.0.1"

      log =
        capture_log([level: :info], fn ->
          assert {:noreply, ^state} = ClusterMonitor.handle_info({:nodeup, node, []}, state)
        end)

      assert log =~ "trusted node joined"

      assert_received {:telemetry_event, [:goodbase, :horde, :node, :up], %{count: 1},
                       %{node: ^node}}
    end

    test "accepts node matching a trusted suffix and emits :up telemetry" do
      attach_node_telemetry(self())
      state = %{trusted_suffixes: [".internal", ".fly.dev"]}
      node = :"app@node1.internal"

      log =
        capture_log([level: :info], fn ->
          assert {:noreply, ^state} = ClusterMonitor.handle_info({:nodeup, node, []}, state)
        end)

      assert log =~ "trusted node joined"

      assert_received {:telemetry_event, [:goodbase, :horde, :node, :up], %{count: 1},
                       %{node: ^node}}
    end

    test "rejects untrusted node, logs warning, and emits :rejected telemetry" do
      attach_node_telemetry(self())
      state = %{trusted_suffixes: [".internal"]}
      node = :"evil@attacker.com"

      log =
        capture_log([level: :warning], fn ->
          assert {:noreply, ^state} = ClusterMonitor.handle_info({:nodeup, node, []}, state)
        end)

      assert log =~ "untrusted node rejected"

      assert_received {:telemetry_event, [:goodbase, :horde, :node, :rejected], %{count: 1},
                       %{node: ^node}}
    end

    test "logs node departure and emits :down telemetry" do
      attach_node_telemetry(self())
      state = %{trusted_suffixes: []}
      node = :"app@node1.internal"

      log =
        capture_log([level: :info], fn ->
          assert {:noreply, ^state} = ClusterMonitor.handle_info({:nodedown, node, []}, state)
        end)

      assert log =~ "node left"

      assert_received {:telemetry_event, [:goodbase, :horde, :node, :down], %{count: 1},
                       %{node: ^node}}
    end

    test "ignores unexpected messages" do
      state = %{trusted_suffixes: []}

      assert {:noreply, ^state} = ClusterMonitor.handle_info(:unexpected, state)
      assert {:noreply, ^state} = ClusterMonitor.handle_info({:other, :msg}, state)
    end
  end
end
