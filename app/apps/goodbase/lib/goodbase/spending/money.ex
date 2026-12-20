defmodule GoodBase.Spending.Money do
  @moduledoc "Exact USD display and policy input, in integer nanodollars."
  @nano 1_000_000_000
  @maximum 9_007_199_254_740_991

  @doc "Formats ledger amounts without rounding."
  @spec format(non_neg_integer()) :: String.t()
  def format(n) when is_integer(n) and n >= 0 do
    fraction =
      rem(n, @nano)
      |> Integer.to_string()
      |> String.pad_leading(9, "0")
      |> String.trim_trailing("0")
      |> String.pad_trailing(2, "0")

    dollars =
      div(n, @nano) |> Integer.to_string() |> String.replace(~r/(?<=\d)(?=(?:\d{3})+$)/, ",")

    "$" <> dollars <> "." <> fraction
  end

  @doc "Parses unsigned decimal USD within the exact JSON integer range."
  @spec parse(term()) :: {:ok, non_neg_integer()} | :error
  def parse(s) when is_binary(s) and byte_size(s) <= 32 do
    if Regex.match?(~r/\A[0-9]+(?:\.[0-9]{1,9})?\z/, s) do
      [whole, fraction | _] = String.split(s, ".") ++ [""]

      nanos =
        String.to_integer(whole) * @nano +
          String.to_integer(String.pad_trailing(fraction, 9, "0"))

      if nanos <= @maximum, do: {:ok, nanos}, else: :error
    else
      :error
    end
  end

  def parse(_), do: :error
end
