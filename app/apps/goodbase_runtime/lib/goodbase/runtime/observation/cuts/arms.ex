defmodule GoodBase.Runtime.Observation.Cuts.Arms do
  @moduledoc "One ETS arbitration row per live selector, held through drain."

  alias GoodBase.Runtime.Observation.{Cut, CutContract, Schema}

  @type table :: :ets.tid() | atom()

  @doc "Creates a claim table owned by the caller with an epoch and a microsecond clock."
  @spec new(boolean(), binary(), (-> integer())) :: :ets.tid()
  def new(named, epoch, clock) do
    options = if named, do: [:named_table], else: []
    table = :ets.new(__MODULE__, [:set, :public, {:read_concurrency, true} | options])
    :ets.insert(table, {:generation, epoch, clock})
    if named, do: :ets.whereis(table), else: table
  end

  @doc "Reserves a view until release, returning `false` on contention. Windows need no row."
  @spec publish(table(), Cut.t(), integer()) :: boolean()
  def publish(_, %{selector: :window}, _), do: true

  def publish(table, cut, expires) do
    selector = cut.selector

    :ets.insert_new(
      table,
      {selector.view_id, cut.observation_id, selector.view, selector.event, cut.bounds.open_us,
       expires, :armed}
    )
  end

  @doc "Atomically records the first matching root before expiry and returns its observation ID."
  @spec claim(table(), CutContract.claim()) ::
          {:ok, binary()} | :unmatched | {:error, :recorder_restarted}
  def claim(table, %{epoch: epoch, view_id: key, view: view, event: event, claim: claim}) do
    with [{:generation, ^epoch, clock}] <- :ets.lookup(table, :generation),
         [{^key, id, ^view, ^event, from, until, :armed} = row] <- :ets.lookup(table, key),
         true <- valid?(claim, from, until),
         true <- clock.() < until,
         true <- consume(table, row, copy(claim)) do
      {:ok, id}
    else
      [{:generation, _, _}] -> {:error, :recorder_restarted}
      _ -> :unmatched
    end
  rescue
    ArgumentError -> {:error, :recorder_restarted}
  end

  defp valid?(%{root_id: root, root_event_id: event, start_us: at} = claim, from, until) do
    map_size(claim) == 3 and is_integer(at) and at >= from and at < until and
      Schema.id?(root, "root_") and Schema.id?(event, "ev_")
  end

  defp valid?(_, _, _), do: false

  defp copy(claim) do
    %{
      claim
      | root_id: :binary.copy(claim.root_id),
        root_event_id: :binary.copy(claim.root_event_id)
    }
  end

  @doc "Marks a live arm as lost if the view disconnects before a claim or expiry."
  @spec lost(table(), binary(), binary()) :: :ok | {:error, :recorder_restarted}
  def lost(table, epoch, key) do
    with [{:generation, ^epoch, clock}] <- :ets.lookup(table, :generation),
         [{_, _, _, _, _, until, :armed} = row] <- :ets.lookup(table, key),
         true <- clock.() < until do
      consume(table, row, :target_lost)
      :ok
    else
      [{:generation, _, _}] -> {:error, :recorder_restarted}
      _ -> :ok
    end
  rescue
    ArgumentError -> {:error, :recorder_restarted}
  end

  # Bind labels as variables so even a registered label like "$1" stays data.
  defp consume(table, {key, id, _, _, _, _, :armed} = row, value) do
    pattern = {key, id, :"$1", :"$2", :"$3", :"$4", :armed}
    replacement = put_elem(row, 6, value)
    :ets.select_replace(table, [{pattern, [], [{:const, replacement}]}]) == 1
  end

  @doc "Returns the current match state while the session still holds its reservation."
  @spec read(table(), Cut.t()) :: Cut.match_state()
  def read(_, %{selector: :window}), do: :window
  def read(table, cut), do: :ets.lookup_element(table, cut.selector.view_id, 7)

  @doc "Prevents further claims and returns the winning match state, including `:no_match`."
  @spec close(table(), Cut.t()) :: Cut.match_state()
  def close(_, %{selector: :window}), do: :window

  def close(table, cut) do
    case :ets.lookup(table, cut.selector.view_id) do
      [{_, _, _, _, _, _, :armed} = row] ->
        consume(table, row, :no_match)
        read(table, cut)

      [row] ->
        elem(row, 6)
    end
  end

  @doc "Only the CUT owner can undo an unmatched fence rejected before writer admission."
  @spec restore(table(), Cut.t()) :: true
  def restore(table, cut), do: :ets.update_element(table, cut.selector.view_id, {7, :armed})

  @doc "Frees the view for another observation once the owner finishes draining or expires the session."
  @spec release(table(), Cut.t()) :: true
  def release(_, %{selector: :window}), do: true
  def release(table, cut), do: :ets.delete(table, cut.selector.view_id)
end
