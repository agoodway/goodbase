defmodule GoodBase.Runtime.Production.Access.Lease do
  @moduledoc """
  One temporary lease per tenant and policy generation. The collector must
  monitor the pid and detach, clear buffers and cancel work on DOWN. Never
  carry data across lease processes. A lease permits passive collection only.
  """

  use GenServer, restart: :temporary

  alias GoodBase.Runtime.Production.Access.Collection
  alias GoodBase.Runtime.Production.Policy

  @renew_ms 2_000
  @ttl_ms 5_000

  @doc "Starts only after initial agreement. Clock returns monotonic milliseconds."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, timeout: @ttl_ms)

  @doc "Checks the exact binding and deadline even if timer messages are delayed."
  @spec valid?(pid(), Policy.pin(), binary()) :: boolean()
  def valid?(pid, pin, account_id) when is_pid(pid) and node(pid) == node() do
    GenServer.call(pid, {:valid, pin, account_id}, 100) == true
  catch
    :exit, _ -> false
  end

  def valid?(_, _, _), do: false

  @impl true
  def init(opts) do
    policy = Keyword.fetch!(opts, :policy)
    id = Keyword.fetch!(opts, :account_id)
    sources = Keyword.fetch!(opts, :sources)
    clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
    check = fn -> Collection.probe(policy, id, sources) end
    start = clock.()

    with {:ok, pin} <- check.(),
         now <- clock.(),
         true <- current?(start, now) do
      state = %{pin: pin, account_id: id, clock: clock, check: check, task: nil}
      {:ok, schedule(state, start, now)}
    else
      _ -> {:stop, :unavailable}
    end
  end

  @impl true
  def handle_call({:valid, pin, id}, _from, state) do
    if current?(state.start, state.clock.()) do
      {:reply, pin === state.pin and id === state.account_id, state}
    else
      {:stop, :normal, false, state}
    end
  end

  @impl true
  def handle_info(:renew, %{task: nil} = state) do
    start = state.clock.()

    if current?(state.start, start) do
      task = Task.async(state.check)
      {:noreply, %{state | task: {task, start}}}
    else
      {:stop, :normal, state}
    end
  end

  def handle_info({ref, result}, %{task: {%Task{ref: ref}, start}} = state) do
    Process.demonitor(ref, [:flush])
    now = state.clock.()

    cond do
      not current?(state.start, now) or not current?(start, now) ->
        {:stop, :normal, state}

      result === {:ok, state.pin} ->
        Process.cancel_timer(state.timer)
        {:noreply, schedule(%{state | task: nil}, start, now)}

      result == {:error, :store_unavailable} ->
        Process.send_after(self(), :renew, 250)
        {:noreply, %{state | task: nil}}

      true ->
        {:stop, :normal, state}
    end
  end

  def handle_info({:expire, start}, %{start: start} = state) do
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: {%Task{ref: ref}, _}} = state),
    do: {:stop, :normal, state}

  def handle_info(_, state), do: {:noreply, state}

  defp current?(start, now),
    do: is_integer(start) and is_integer(now) and (now - start) in 0..(@ttl_ms - 1)

  defp schedule(state, start, now) do
    elapsed = now - start
    Process.send_after(self(), :renew, max(0, @renew_ms - elapsed))
    timer = Process.send_after(self(), {:expire, start}, @ttl_ms - elapsed)
    Map.merge(state, %{start: start, timer: timer})
  end

  @impl true
  def terminate(_, %{task: {task, _}}) do
    Task.shutdown(task, :brutal_kill)
    :ok
  end

  def terminate(_, _), do: :ok
end
