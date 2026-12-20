defmodule GoodBase.Runtime.Observation.Store.Control do
  @moduledoc """
  Four admission slots before the writer mailbox. GenServer.call monitors
  the pinned writer. Only the writer recycles slots, including on timeout,
  so a suspended writer cannot accumulate abandoned requests.
  """

  @doc "Registers the caller as writer, publishes the ingress handle and returns the slot table."
  def new(handle) do
    slots = :ets.new(__MODULE__, [:public])
    :ets.new(__MODULE__, [:named_table, :protected])
    :ets.insert(__MODULE__, [{:handle, handle}, {:writer, {self(), slots}}])
    slots
  end

  @doc "Returns the current writer's ingress handle or `{:error, :disabled}` if absent."
  def ingress do
    {:ok, :ets.lookup_element(__MODULE__, :handle, 2)}
  rescue
    ArgumentError -> {:error, :disabled}
  end

  @doc """
  Reserves one of four slots and calls the pinned writer with a timeout in milliseconds.
  Returns `{:error, :busy}` immediately when all slots are occupied.
  """
  def call(request, timeout) do
    {writer, slots} = :ets.lookup_element(__MODULE__, :writer, 2)
    deadline = System.monotonic_time(:millisecond) + timeout
    ref = make_ref()

    case Enum.find(1..4, &:ets.insert_new(slots, {&1, self(), ref, deadline})) do
      nil -> {:error, :busy}
      slot -> GenServer.call(writer, {slot, ref, request}, timeout)
    end
  rescue
    ArgumentError -> {:error, :recorder_restarted}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :recorder_restarted}
  end

  @doc """
  Runs the request for a live caller with a matching, unexpired reservation.
  The writer releases the matching slot even when the request has timed out.
  """
  def run(slots, {slot, ref, request}, {caller, _}, state, fun) do
    case :ets.lookup(slots, slot) do
      [{_, ^caller, ^ref, deadline}] ->
        result =
          if System.monotonic_time(:millisecond) < deadline and Process.alive?(caller) do
            fun.(request, state)
          else
            {{:error, :timeout}, state}
          end

        :ets.delete(slots, slot)
        result

      _ ->
        {{:error, :timeout}, state}
    end
  end

  @doc "Frees reservations left by dead callers, including those that never sent a request."
  def reap(slots) do
    for {_, caller, _, _} = lease <- :ets.tab2list(slots), not Process.alive?(caller) do
      :ets.delete_object(slots, lease)
    end
  end
end
