defmodule GoodBase.Runtime.Observation.Jobs.Associations do
  @moduledoc """
  Fixed FIFO of enqueue edges owned by EMIT. One slot per ticket modulo
  capacity keeps even interrupted producers bounded. Lookup matches at most
  1,024 slots without maintaining a second index across process failures.
  """

  @capacity 1024
  @ttl_us 300_000_000

  @doc "Allocates an unnamed table with the lifetime of its emitter."
  @spec new() :: map()
  def new do
    %{
      slots: :ets.new(__MODULE__, [:set, :public, write_concurrency: true]),
      ticket: :atomics.new(1, signed: false)
    }
  end

  @doc "Reports displaced live evidence or a failed concurrent replacement."
  @spec put(map(), binary(), binary(), binary(), integer()) :: :ok | :mapping_lost
  def put(%{slots: slots, ticket: counter}, run, root, span, time) do
    ticket = :atomics.add_get(counter, 1, 1)
    slot = rem(ticket, @capacity)
    entry = {slot, ticket, run, root, span, time + @ttl_us}

    if :ets.insert_new(slots, entry) do
      :ok
    else
      replace(slots, entry, time)
    end
  end

  defp replace(slots, {slot, ticket, _, _, _, _} = entry, time) do
    case :ets.lookup(slots, slot) do
      [old = {_, previous, _, _, _, expires}] when previous < ticket ->
        replaced = :ets.select_replace(slots, [{old, [], [{:const, entry}]}])
        if replaced == 1 and expires <= time, do: :ok, else: :mapping_lost

      _ ->
        :mapping_lost
    end
  end

  @doc "Requires a single live edge at the start of the invocation."
  @spec get(map(), binary() | nil, integer()) :: {binary(), binary()} | nil
  def get(_, nil, _), do: nil

  def get(%{slots: slots}, run, time) do
    match =
      {{:_, :_, run, :"$1", :"$2", :"$3"}, [{:>, :"$3", time}, {:"=<", :"$3", time + @ttl_us}],
       [{{:"$1", :"$2"}}]}

    case :ets.select(slots, [match]) do
      [edge] -> edge
      _ -> nil
    end
  end

  @doc "Reclaims expired entries independently of lookup-time enforcement."
  @spec expire(map(), integer()) :: non_neg_integer()
  def expire(%{slots: slots}, time) do
    :ets.select_delete(slots, [{{:_, :_, :_, :_, :_, :"$1"}, [{:"=<", :"$1", time}], [true]}])
  end
end
