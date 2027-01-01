defmodule GoodBase.Runtime.Production.Access.Lease do
  @moduledoc """
  One temporary lease per node and policy generation, for every account that
  policy records. The collector must monitor the pid and detach, clear buffers
  and cancel work on DOWN. Never carry data across lease processes. A lease
  permits passive collection only.

  Each renewal also reads which accounts are not active into a table the lease
  owns, before it extends the deadline. So an account suspended at any moment
  stops within one lease lifetime, and one made active again resumes at the next
  renewal. Only inactive accounts are read, so active ones cost nothing.
  """

  use GenServer, restart: :temporary

  alias GoodBase.Runtime.Production.Access.Collection
  alias GoodBase.Runtime.Production.Policy

  @renew_ms 2_000
  @ttl_ms 5_000

  @doc "Starts only after initial agreement. Clock returns monotonic milliseconds."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, timeout: @ttl_ms)

  @doc "Checks the exact pin and deadline even if timer messages are delayed."
  @spec valid?(pid(), Policy.pin()) :: boolean()
  def valid?(pid, pin), do: call(pid, {:valid, pin}) == true

  @doc "Also checks that the policy records this account and that it was active at the last renewal."
  @spec valid?(pid(), Policy.pin(), binary()) :: boolean()
  def valid?(pid, pin, account_id), do: call(pid, {:valid, pin, account_id}) == true

  @opaque watch :: {:ets.tid(), (-> integer())}

  @doc "Bind a synchronous collector to this lease's renewal clock at registration."
  @spec watch(pid(), Policy.pin()) :: {:ok, watch()} | :error
  def watch(pid, pin), do: call(pid, {:watch, pin})

  defp call(pid, request) when is_pid(pid) and node(pid) == node() do
    GenServer.call(pid, request, 100)
  catch
    :exit, _ -> :error
  end

  defp call(_, _), do: :error

  @doc """
  Check the deadline without a mailbox round trip. Lease exit destroys the table.
  A pending renewal never authorizes.
  """
  @spec current?(watch()) :: boolean()
  def current?(watch), do: status(watch) == :current

  @doc "Check one account and the deadline. The caller knows that the policy records it."
  @spec current?(watch(), binary()) :: boolean()
  def current?(watch, account_id), do: status(watch, account_id) == :current

  @doc "The status for one account. An inactive account keeps nothing it has staged."
  @spec status(watch(), binary()) :: :current | :pending | :expired | :inactive
  def status({table, _} = watch, account_id) do
    if :ets.member(table, account_id), do: :inactive, else: status(watch)
  rescue
    ArgumentError -> :expired
  end

  @doc "The writer defers pending rows until the lease confirms or rejects the renewal."
  @spec status(watch()) :: :current | :pending | :expired
  def status({table, clock}) do
    start = :ets.lookup_element(table, :start, 2)
    if fresh?(start, clock.()), do: :current, else: recheck(table, clock, start)
  rescue
    ArgumentError -> :expired
  end

  # A renewal that starts after the expiry sample cannot pass its deadline check.
  defp recheck(table, clock, start) do
    now = clock.()

    case :ets.lookup(table, :start) do
      [{:start, ^start, nil}] ->
        :expired

      [{:start, renewed, pending}] ->
        cond do
          fresh?(renewed, now) -> :current
          renewed > now or fresh?(pending, now) -> :pending
          true -> :expired
        end
    end
  end

  @impl true
  def init(opts) do
    policy = Keyword.fetch!(opts, :policy)
    sources = Keyword.fetch!(opts, :sources)
    clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
    check = fn -> Collection.renew(policy, sources) end
    start = clock.()

    with {:ok, inactive} <- check.(),
         now <- clock.(),
         true <- fresh?(start, now) do
      state = %{
        policy: policy,
        pin: Policy.pin(policy),
        clock: clock,
        check: check,
        task: nil,
        watch: :ets.new(__MODULE__, [:protected, read_concurrency: true]),
        inactive: MapSet.new()
      }

      {:ok, state |> suspend(inactive) |> schedule(start, now)}
    else
      _ -> {:stop, :unavailable}
    end
  end

  @impl true
  def handle_call(request, _from, state) do
    if fresh?(state.start, state.clock.()),
      do: {:reply, answer(request, state), state},
      else: {:stop, :normal, :error, state}
  end

  defp answer({:valid, pin}, state), do: pin === state.pin

  defp answer({:valid, pin, id}, state) do
    match?({:ok, _}, Policy.account(state.policy, pin, id)) and
      not MapSet.member?(state.inactive, id)
  end

  defp answer({:watch, pin}, %{pin: pin} = state), do: {:ok, {state.watch, state.clock}}
  defp answer(_, _), do: :error

  @impl true
  def handle_info(:renew, %{task: nil} = state) do
    start = state.clock.()

    if fresh?(state.start, start) do
      task = Task.async(state.check)
      {:noreply, %{state | task: {task, start}}}
    else
      {:stop, :normal, state}
    end
  end

  def handle_info({ref, result}, %{task: {%Task{ref: ref}, start}} = state) do
    Process.demonitor(ref, [:flush])
    state = confirm(state, result, start)
    now = state.clock.()

    cond do
      not fresh?(state.start, now) or not fresh?(start, now) ->
        {:stop, :normal, state}

      match?({:ok, _}, result) ->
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

  defp fresh?(start, now),
    do: is_integer(start) and is_integer(now) and (now - start) in 0..(@ttl_ms - 1)

  # The deadline moves only after the accounts this renewal found inactive are out.
  # Publish it before the deadline check, so an observer can tell its expiry may be stale.
  defp confirm(state, {:ok, inactive}, start) do
    state = suspend(state, inactive)
    publish(state.watch, state.start, start)
    state
  end

  defp confirm(state, _, _), do: state

  defp publish(table, start, pending), do: :ets.insert(table, {:start, start, pending})

  # Only the difference is written, so a renewal that changes nothing touches no row.
  defp suspend(state, ids) do
    inactive = MapSet.new(ids)
    :ets.insert(state.watch, for(id <- MapSet.difference(inactive, state.inactive), do: {id}))
    for id <- MapSet.difference(state.inactive, inactive), do: :ets.delete(state.watch, id)
    %{state | inactive: inactive}
  end

  defp schedule(state, start, now) do
    publish(state.watch, start, nil)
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
