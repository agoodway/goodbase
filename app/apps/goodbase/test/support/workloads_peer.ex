defmodule GoodBase.WorkloadsPeer do
  @moduledoc false

  alias GoodBase.Workloads

  def boot do
    :ok = Workloads.configure!()
    {:ok, pid} = Workloads.Supervisor.start_link([])
    Process.unlink(pid)
    :ok
  end

  def observe do
    {:ok, pid} = Task.start(&relay/0)

    :telemetry_test.attach_event_handlers(pid, [
      [:goodbase, :workloads, :join],
      [:goodbase, :workloads, :leave]
    ])

    pid
  end

  def next_event(pid) do
    send(pid, {:next, self()})

    receive do
      {:event, event} -> event
    after
      3000 -> raise "missing workload telemetry"
    end
  end

  defp relay do
    receive do
      {:next, caller} ->
        receive do
          {event, _ref, measurements, metadata} ->
            send(caller, {:event, {event, measurements, metadata}})
        end
    end

    relay()
  end

  def advertise do
    {:ok, pid} = Agent.start(fn -> Workloads.register(:pools, :small) end)
    pid
  end

  def drain(pid), do: Agent.update(pid, fn _ -> Workloads.unregister(:pools, :small) end)
end
