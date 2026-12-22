defmodule GoodBase.Payments.Money do
  @moduledoc """
  Currency minor-unit exponents and display formatting for Stripe amounts.

  Stripe represents amounts in the smallest currency unit (minor units). Most
  currencies use 2 decimal places (`usd`, `eur`, `gbp`), zero-decimal currencies
  use 0 (`jpy`, `krw`, `vnd`, ...), and three-decimal currencies use 3 (`bhd`,
  `kwd`, `omr`, `jod`, `tnd`).
  """

  @zero_decimal MapSet.new(~w(
    bif clp djf gnf jpy kmf krw mga pyg rwf ugx vnd vuv xaf xof xpf
  ))

  @three_decimal MapSet.new(~w(bhd jod kwd omr tnd))

  @symbols %{
    "usd" => "$",
    "eur" => "€",
    "gbp" => "£",
    "jpy" => "¥",
    "krw" => "₩",
    "cad" => "CA$",
    "aud" => "A$",
    "chf" => "CHF ",
    "inr" => "₹",
    "brl" => "R$",
    "mxn" => "MX$",
    "sgd" => "S$",
    "hkd" => "HK$",
    "nzd" => "NZ$",
    "vnd" => "₫"
  }

  @doc "Normalizes a currency string or atom to a trimmed lowercase ISO 4217 code."
  @spec normalize_currency(String.t() | atom()) :: String.t()
  def normalize_currency(currency) when is_atom(currency),
    do: currency |> Atom.to_string() |> normalize_currency()

  def normalize_currency(currency) when is_binary(currency),
    do: currency |> String.trim() |> String.downcase()

  @doc "Returns the number of minor-unit decimal places (`0`, `2`, or `3`) for `currency`."
  @spec exponent(String.t() | atom()) :: 0 | 2 | 3
  def exponent(currency) do
    code = normalize_currency(currency)

    cond do
      MapSet.member?(@zero_decimal, code) -> 0
      MapSet.member?(@three_decimal, code) -> 3
      true -> 2
    end
  end

  @doc """
  Formats an integer minor-unit amount for display in `currency`.

  ## Examples

      iex> GoodBase.Payments.Money.format(1900, "usd")
      "$19.00"

      iex> GoodBase.Payments.Money.format(1900, "jpy")
      "¥1,900"

      iex> GoodBase.Payments.Money.format(1500, "kwd")
      "KWD 1.500"
  """
  @spec format(integer(), String.t() | atom()) :: String.t()
  def format(amount, currency) when is_integer(amount) do
    code = normalize_currency(currency)
    exp = exponent(code)
    sign = if amount < 0, do: "-", else: ""
    abs_amount = abs(amount)

    number =
      case exp do
        0 ->
          add_thousands_separators(Integer.to_string(abs_amount))

        decimals ->
          factor = Integer.pow(10, decimals)
          whole = div(abs_amount, factor)

          frac =
            abs_amount |> rem(factor) |> Integer.to_string() |> String.pad_leading(decimals, "0")

          add_thousands_separators(Integer.to_string(whole)) <> "." <> frac
      end

    prefix = Map.get(@symbols, code, String.upcase(code) <> " ")
    sign <> prefix <> number
  end

  defp add_thousands_separators(digits) do
    digits
    |> String.reverse()
    |> String.graphemes()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end
end
