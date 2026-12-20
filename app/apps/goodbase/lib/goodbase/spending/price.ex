defmodule GoodBase.Spending.Price do
  @moduledoc "Exact USD nanodollar arithmetic for complete, bounded provider usage."
  @max 9_223_372_036_854_775_807

  @doc "Validates money, call and optional quantity ceilings."
  def limits?(%{"money" => _, "calls" => _} = limits), do: vector?(limits)
  def limits?(_), do: false

  @doc "Returns the complete charge vector, rounding each line independently."
  def charge(lines, quantities) when is_map(lines) and is_map(quantities) do
    with true <- map_size(lines) > 0 and map_size(lines) == map_size(quantities),
         true <-
           vector?(quantities) and not Map.has_key?(quantities, "money") and
             not Map.has_key?(quantities, "calls"),
         total when total in 0..@max <- Enum.reduce_while(lines, 0, &line(&1, &2, quantities)) do
      {:ok, Map.merge(quantities, %{"money" => total, "calls" => 1})}
    else
      _ -> {:error, :unpriced}
    end
  end

  def charge(_, _), do: {:error, :unpriced}

  defp vector?(v),
    do:
      Enum.all?(v, fn {k, n} ->
        is_binary(k) and Regex.match?(~r/\A[a-z][a-z0-9_]{0,47}\z/, k) and n in 0..@max
      end)

  defp line(
         {key, %{"rate" => rate, "block" => block, "increment" => inc, "minimum" => minimum}},
         sum,
         q
       )
       when rate in 0..@max and block in 1..@max and inc in 1..@max and minimum in 0..@max and
              is_map_key(q, key) do
    rounded = ceil_div(q[key], inc) * inc
    {:cont, sum + max(minimum, ceil_div(rounded * rate, block))}
  end

  defp line(_, _, _), do: {:halt, :invalid}
  defp ceil_div(n, d), do: div(n + d - 1, d)
end
