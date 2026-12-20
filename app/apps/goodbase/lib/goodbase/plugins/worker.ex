defmodule GoodBase.Plugins.Worker do
  @moduledoc false
  use GenServer, restart: :temporary, shutdown: 5000
  alias GoodBase.Plugins.{Activation, Lease}
  alias GoodBase.Repo

  @doc "Registers the host wrapper locally before claiming its lease."
  def start_link({id, _, _, _} = args),
    do:
      GenServer.start_link(__MODULE__, args,
        name: {:via, Registry, {GoodBase.Plugins.Registry, id}}
      )

  @impl true
  def init({_, ref, key, spec}) do
    Process.flag(:trap_exit, true)

    case Lease.claim(ref, key) do
      {:ok, token} ->
        Process.send_after(self(), :renew, 10_000)
        send(self(), :tick)
        {:ok, %{token: token, spec: spec, task: nil, renewal: nil}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_info(:renew, %{renewal: nil, token: token} = state) do
    renewal = Task.async(fn -> Lease.renew(token) end)
    {:noreply, %{state | renewal: renewal}}
  end

  def handle_info({ref, {:ok, :updated}}, %{renewal: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    Process.send_after(self(), :renew, 10_000)
    {:noreply, %{state | renewal: nil}}
  end

  def handle_info({ref, _}, %{renewal: %{ref: ref}} = state), do: lost(state)
  def handle_info({:DOWN, ref, _, _, _}, %{renewal: %{ref: ref}} = state), do: lost(state)

  def handle_info(:tick, %{task: nil, token: token, spec: spec} = state) do
    task = Task.async(fn -> tick(token, spec) end)
    Process.send_after(self(), {:timeout, task.ref}, spec.timeout)
    {:noreply, %{state | task: task}}
  end

  def handle_info({ref, :ok}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    Process.send_after(self(), :tick, state.spec.interval)
    {:noreply, %{state | task: nil}}
  end

  def handle_info({ref, _}, %{task: %{ref: ref}} = state), do: failed(state)
  def handle_info({:timeout, ref}, %{task: %{ref: ref}} = state), do: failed(state)
  def handle_info({:DOWN, ref, _, _, _}, %{task: %{ref: ref}} = state), do: failed(state)
  def handle_info(_, state), do: {:noreply, state}
  defp lost(state), do: {:stop, {:shutdown, :lost}, state}
  defp failed(state), do: {:stop, {:shutdown, :tick_failed}, state}

  defp tick(token, spec) do
    context = Map.put(Map.from_struct(token.ref), :fence, token.fence)

    services = %{
      effect: fn fun -> Activation.effect(token.ref, token.key, token, fn -> :ok end, fun) end,
      write: fn fun -> write(token, fun) end
    }

    with {:ok, :ready} <- write(token, fn -> {:ok, :ready} end),
         :ok <- spec.callback.tick(token.key, context, services) do
      :ok
    else
      _ -> :failed
    end
  catch
    _, _ -> :failed
  end

  defp write(token, fun) do
    Repo.transact(fn ->
      with {:ok, _} <- Activation.check(token.ref, token.key),
           :ok <- Lease.verify(token),
           do: fun.()
    end)
  end

  @impl true
  def terminate(_, state) do
    if state.task, do: Task.shutdown(state.task, :brutal_kill)
    if state.renewal, do: Task.shutdown(state.renewal, :brutal_kill)
    Lease.release(state.token)
    :ok
  end
end
