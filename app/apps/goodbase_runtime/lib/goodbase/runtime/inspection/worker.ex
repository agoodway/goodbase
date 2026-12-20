defmodule GoodBase.Runtime.Inspection.Worker do
  @moduledoc "Heap and lifetime isolation for collectors and individual OTP calls."

  @heap %{size: 1_000_000, kill: true, error_logger: false}

  @doc "Runs a read until its absolute monotonic deadline or owner death."
  def run(deadline, fun) do
    if deadline <= System.monotonic_time(:millisecond) do
      {:error, :timeout}
    else
      owner = self()
      token = make_ref()

      {pid, ref} =
        :erlang.spawn_opt(__MODULE__, :execute, [owner, token, fun], [
          :monitor,
          max_heap_size: @heap
        ])

      await(pid, ref, token, deadline)
    end
  end

  @doc false
  @spec execute(pid(), reference(), (-> term())) :: no_return()
  def execute(owner, token, fun) do
    worker = self()
    spawn(fn -> watch(owner, worker) end)
    result = safe_read(fun)
    exit({token, result})
  end

  defp safe_read(fun) do
    fun.()
  catch
    _, _ -> {:error, :unavailable}
  end

  defp watch(owner, worker) do
    owner_ref = Process.monitor(owner)
    worker_ref = Process.monitor(worker)

    receive do
      {:DOWN, ^owner_ref, _, _, _} -> Process.exit(worker, :kill)
      {:DOWN, ^worker_ref, _, _, _} -> :ok
    end
  end

  defp await(pid, ref, token, deadline) do
    receive do
      {:DOWN, ^ref, :process, ^pid, {^token, result}} -> result
      {:DOWN, ^ref, :process, ^pid, _} -> {:error, :unavailable}
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        {:error, :timeout}
    end
  end
end
