defmodule GoodBase.Runtime.Providers.Worker do
  @moduledoc "Isolates trusted provider callbacks from request and catalog lifetimes."

  @heap %{size: 1_000_000, kill: true, error_logger: false}

  @doc "Bound callback time and heap size, and reap work when its owner exits."
  @spec run(integer(), (integer() -> term())) :: term()
  def run(deadline, callback) do
    now = System.monotonic_time(:millisecond)

    if now < deadline do
      collect(callback, min(deadline, now + 100))
    else
      {:error, :timeout}
    end
  end

  defp collect(callback, limit) do
    owner = self()
    tag = make_ref()

    run = fn ->
      worker = self()
      spawn(fn -> watch(owner, worker) end)
      exit({tag, invoke(callback, limit)})
    end

    {worker, monitor} = :erlang.spawn_opt(run, [:monitor, max_heap_size: @heap])

    receive do
      {:DOWN, ^monitor, :process, ^worker, {^tag, result}} ->
        if remaining(limit) > 0, do: result, else: {:error, :timeout}

      {:DOWN, ^monitor, :process, ^worker, _} ->
        {:error, :provider_failed}
    after
      remaining(limit) ->
        Process.exit(worker, :kill)
        Process.demonitor(monitor, [:flush])
        {:error, :timeout}
    end
  end

  defp invoke(callback, deadline) do
    callback.(deadline)
  catch
    _, _ -> {:error, :provider_failed}
  end

  defp remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  defp watch(owner, worker) do
    owner_ref = Process.monitor(owner)
    worker_ref = Process.monitor(worker)

    receive do
      {:DOWN, ^owner_ref, :process, _, _} -> Process.exit(worker, :kill)
      {:DOWN, ^worker_ref, :process, _, _} -> :ok
    end
  end
end
