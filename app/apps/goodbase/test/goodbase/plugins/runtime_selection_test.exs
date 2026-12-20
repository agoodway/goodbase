defmodule GoodBase.Plugins.RuntimeSelectionTest do
  use ExUnit.Case, async: false

  alias GoodBase.RuntimeSelectionPeer, as: Fixture
  alias GoodBase.RuntimeSelectionPeer.{Dynamic, First, Second}
  alias GoodBase.TestPeer

  test "a timer, grouped jobs and a dynamic listener follow exact selections across restarts" do
    with_nodes(fn left, right ->
      assert {timer, nil, 1} = call(left, :boot, ["selection_fixture:timer"])
      assert is_pid(timer)
      :ok = call(left, :install)
      assert {nil, workers, 0} = call(right, :boot, ["selection_fixture:jobs"])
      assert is_pid(workers)

      :ok = TestPeer.call(right, PgFlow.FlowStarter, :await_ready, [])

      jobs =
        for job <- [First, Second], do: TestPeer.call(right, PgFlow, :check_worker, [job]).pid

      assert :disabled = call(right, :dynamic)
      :ok = call(left, :stop)
      refute alive?(left, timer)
      assert {nil, nil, 0} = call(left, :boot, ["none"])

      for {job, label} <- [{First, "a"}, {Second, "b"}] do
        assert {:ok, _} = call(left, :enqueue, [job, label])
      end

      executor = Atom.to_string(right.node)
      eventually(fn -> call(left, :results) == [["a", executor], ["b", executor]] end)
      :ok = call(right, :stop)
      refute alive?(right, workers)
      refute Enum.any?(jobs, &alive?(right, &1))
      assert {nil, _, 0} = call(right, :boot, ["selection_fixture:dynamic"])
      assert {:ok, worker} = call(right, :dynamic)
      fallback = TestPeer.call(right, :sys, :get_state, [worker]).fallback_timer_ref
      assert is_reference(fallback)
      assert {:ok, _} = call(left, :enqueue, [Dynamic, "c"])
      expected = [["a", executor], ["b", executor], ["c", executor]]
      eventually(fn -> call(left, :results) == expected end)
      refute TestPeer.call(right, :sys, :get_state, [worker]).fallback_timer_ref == fallback
      assert {:ok, ^worker} = call(right, :dynamic)
      :ok = call(right, :stop)
      refute alive?(right, worker)
      assert {:error, :not_started} = call(right, :dynamic)
      assert {nil, nil, 0} = call(right, :boot, [:excluded])
      assert :disabled = call(right, :dynamic)
      assert call(right, :results) == expected
    end)
  end

  test "a standby takes over during a blocked drain and the stale owner cannot write or release" do
    with_nodes(fn left, right ->
      assert {nil, nil, 1} = call(left, :boot, ["selection_fixture:cluster"])
      eventually(fn -> is_pid(whereis(left, :cluster)) end)
      old = call(left, :token)
      assert {:ok, :written} = call(left, :write, [old])

      assert {timer, nil, 2} =
               call(right, :boot, ["selection_fixture:cluster,selection_fixture:timer"])

      assert is_pid(timer)
      refute call(right, :token)
      refute whereis(right, :cluster)
      :ok = call(left, :drain)
      eventually(fn -> is_pid(whereis(left, :draining)) end)
      :ok = call(right, :expire)
      eventually(fn -> is_pid(whereis(right, :cluster)) end)
      assert is_pid(whereis(left, :draining))
      assert {:error, :stale_binding} = call(left, :write, [old])
      :ok = TestPeer.call(left, Process, :send, [:draining, :finish, []])
      eventually(fn -> is_nil(whereis(left, Fixture)) end)
      fresh = call(right, :token)
      assert fresh.fence > old.fence
      assert {:ok, :written} = call(right, :write, [fresh])
      assert length(call(right, :results)) == 2
    end)
  end

  defp with_nodes(fun) do
    TestPeer.with_database(fn config ->
      TestPeer.with_peer(config, [], fn left ->
        :ok = call(left, :prepare)
        :ok = call(left, :migrate)

        with_standby(config, left, fun)
      end)
    end)
  end

  defp with_standby(config, left, fun) do
    TestPeer.with_peer(config, [], fn right ->
      :ok = call(right, :prepare)
      :ok = TestPeer.connect(left, right)
      fun.(left, right)
    end)
  end

  defp call(peer, function, args \\ []), do: TestPeer.call(peer, Fixture, function, args)
  defp whereis(peer, name), do: TestPeer.call(peer, Process, :whereis, [name])
  defp alive?(peer, pid), do: TestPeer.call(peer, Process, :alive?, [pid])

  defp eventually(fun, remaining \\ 150)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, remaining) do
    unless fun.() do
      Process.sleep(20)
      eventually(fun, remaining - 1)
    end
  end
end
