defmodule GoodBase.Runtime.Production.RateWindow do
  @moduledoc """
  Fixed-memory per-second quotas for concurrent ingress producers. The slot also
  tells when it was last used, so its owner can close it once it is idle. Closing
  and charging change the same word, so no producer can use a closed slot.
  """

  @window_stride 4096
  # Later than any second, so a closed slot refuses every charge.
  @closed 4_611_686_018_427_387_904

  @doc "Charge one event, shedding on sustained contention."
  @spec take(:atomics.atomics_ref(), pos_integer(), integer(), non_neg_integer()) :: boolean()
  def take(rate, slot, second, limit) when limit >= 0 and limit < @window_stride,
    do: charge(rate, slot, second * @window_stride, limit, 8)

  defp charge(_, _, _, _, 0), do: false

  defp charge(rate, slot, base, limit, attempts) do
    old = :atomics.get(rate, slot)
    next = max(old, base) + 1

    cond do
      next > base + limit -> false
      :atomics.compare_exchange(rate, slot, old, next) == :ok -> true
      true -> charge(rate, slot, base, limit, attempts - 1)
    end
  end

  @doc "Record use in this second without charging it. False once the slot is closed."
  @spec touch(:atomics.atomics_ref(), pos_integer(), integer()) :: boolean()
  def touch(rate, slot, second) do
    base = second * @window_stride

    case :atomics.get(rate, slot) do
      @closed ->
        false

      old when old >= base ->
        true

      old ->
        :atomics.compare_exchange(rate, slot, old, base) == :ok or touch(rate, slot, second)
    end
  end

  @doc "Close a slot last used before this second, or return the second it was last used."
  @spec close(:atomics.atomics_ref(), pos_integer(), integer()) :: :closed | {:used, integer()}
  def close(rate, slot, second) do
    old = :atomics.get(rate, slot)
    used = div(old, @window_stride)

    cond do
      used >= second -> {:used, used}
      :atomics.compare_exchange(rate, slot, old, @closed) == :ok -> :closed
      true -> close(rate, slot, second)
    end
  end

  @doc "Whether the owner has closed this slot. Closing is final."
  @spec closed?(:atomics.atomics_ref(), pos_integer()) :: boolean()
  def closed?(rate, slot), do: :atomics.get(rate, slot) == @closed
end
