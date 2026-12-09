defmodule GoodBase.Routines.SupervisorTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias GoodBase.Routines.Supervisor, as: RoutinesSupervisor

  test "start_workers/2 logs a worker that fails and starts the rest" do
    parent = self()

    start = fn
      BrokenFlow ->
        {:error, :boom}

      module ->
        send(parent, {:started, module})
        {:ok, parent}
    end

    log =
      capture_log(fn ->
        assert :ok = RoutinesSupervisor.start_workers([BrokenFlow, OkFlow], start)
      end)

    assert log =~ "BrokenFlow" and log =~ ":boom"
    assert_received {:started, OkFlow}
  end

  test "runs the Jido instance and, without PgFlow config, no worker task" do
    ids = for {id, _pid, _type, _modules} <- Supervisor.which_children(RoutinesSupervisor), do: id
    assert GoodBase.Routines.Jido in ids
    refute :workers in ids
  end
end
