defmodule GoodBase.Realtime.Limits do
  @moduledoc false
  use GenServer

  @doc "Starts the per-node subscription and join counters."
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @doc "Counts a join attempt and monitors admitted channel processes until exit."
  @spec admit({:oauth, String.t()}) :: :ok | :limited
  def admit({:oauth, user_id} = key) when is_binary(user_id),
    do: GenServer.call(__MODULE__, key)

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call(key, {pid, _}, state) do
    {active, attempts} = Map.get(state, key, {0, 0})
    if attempts == 0, do: Process.send_after(self(), {:reset, key}, 60_000)

    if active >= Application.get_env(:goodbase_realtime, :max_topics, 20) or
         attempts >= Application.get_env(:goodbase_realtime, :max_joins, 60) do
      {:reply, :limited, Map.put(state, key, {active, attempts + 1})}
    else
      ref = Process.monitor(pid)
      {:reply, :ok, state |> Map.put(key, {active + 1, attempts + 1}) |> Map.put(ref, key)}
    end
  end

  @impl true
  def handle_info({:reset, key}, state), do: update(state, key, 0, :reset)

  def handle_info({:DOWN, ref, _, _, _}, state),
    do: update(Map.delete(state, ref), state[ref], -1, :keep)

  defp update(state, key, delta, mode) do
    {n, count} = state[key]

    case {n + delta, if(mode == :reset, do: 0, else: count)} do
      {0, 0} -> {:noreply, Map.delete(state, key)}
      pair -> {:noreply, Map.put(state, key, pair)}
    end
  end
end
