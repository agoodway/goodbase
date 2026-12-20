defmodule GoodBase.Runtime.GenerationTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias GoodBase.Runtime.Fixtures
  alias GoodBase.Runtime.Generation

  test "test generations are isolated and have no local transport slot" do
    first = Fixtures.start_generation!()
    second = Fixtures.start_generation!()
    first_worker = worker(first)
    second_worker = worker(second)
    refute first_worker == second_worker
    assert {:registered_name, []} == Process.info(first_worker, :registered_name)
    refute Process.whereis(GoodBase.Runtime.Workers)
    assert_raise ArgumentError, fn -> Fixtures.start_generation!(listener: [Task.Supervisor]) end
  end

  @tag capture_log: true
  test "state loss replaces siblings in order and the third failure stops only the generation" do
    parent = self()

    probe = fn id ->
      Supervisor.child_spec({Agent, fn -> send(parent, {id, self()}) end}, id: id)
    end

    slots = [process_refs: [probe.(:refs)], identity: [probe.(:identity)]]
    {:ok, root} = Supervisor.start_link([{Generation, slots}], strategy: :one_for_one)
    [{Generation, generation, _, _}] = Supervisor.which_children(root)
    monitor = Process.monitor(generation)

    for _ <- 1..3 do
      assert_receive {first, identity}, 1_000
      assert first == :identity
      assert_receive {:refs, refs}, 1_000
      identity_monitor = Process.monitor(identity)
      Process.exit(refs, :kill)
      assert_receive {:DOWN, ^identity_monitor, :process, ^identity, _}, 1_000
    end

    assert_receive {:DOWN, ^monitor, :process, ^generation, :shutdown}, 1_000
    assert Supervisor.which_children(root) == []
    Supervisor.stop(root)
  end

  test "failed initialization leaves a running root with a bounded warning" do
    failed = %{id: :unavailable, start: {__MODULE__, :unavailable, []}}

    log =
      capture_log(fn ->
        {:ok, root} =
          Supervisor.start_link([{Generation, identity: [failed]}], strategy: :one_for_one)

        assert Supervisor.which_children(root) == []
        Supervisor.stop(root)
      end)

    assert log =~ "GoodBase Runtime disabled after generation startup failed"
    refute log =~ "private_detail"
  end

  def unavailable, do: {:error, :private_detail}

  defp worker(generation) do
    [{Task.Supervisor, pid, :supervisor, _}] = Supervisor.which_children(generation)
    pid
  end
end
