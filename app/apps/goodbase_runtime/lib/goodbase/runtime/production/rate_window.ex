defmodule GoodBase.Runtime.Production.RateWindow do
  @moduledoc "Fixed-memory per-second quotas for concurrent ingress producers."

  @window_stride 4096

  @doc "Charge one event, shedding on sustained contention."
  @spec take(reference(), pos_integer(), integer(), non_neg_integer()) :: boolean()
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
end
