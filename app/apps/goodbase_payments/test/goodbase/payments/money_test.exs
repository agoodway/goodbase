defmodule GoodBase.Payments.MoneyTest do
  use ExUnit.Case, async: true

  alias GoodBase.Payments.Money

  describe "exponent/1" do
    test "returns 0 for zero-decimal, 3 for three-decimal, and 2 by default" do
      for code <- ~w(jpy JPY krw vnd xof) do
        assert Money.exponent(code) == 0
      end

      for code <- ~w(bhd KWD omr jod tnd) do
        assert Money.exponent(code) == 3
      end

      for code <- [:usd, "USD", "eur", "gbp", "cad"] do
        assert Money.exponent(code) == 2
      end
    end
  end

  describe "format/2" do
    test "formats 2-decimal, 0-decimal, 3-decimal, negative, and unknown currencies" do
      assert Money.format(0, "usd") == "$0.00"
      assert Money.format(1900, "usd") == "$19.00"
      assert Money.format(123_456_789, "eur") == "€1,234,567.89"
      assert Money.format(-505, "gbp") == "-£5.05"
      assert Money.format(1900, "jpy") == "¥1,900"
      assert Money.format(25_000, :krw) == "₩25,000"
      assert Money.format(1500, "bhd") == "BHD 1.500"
      assert Money.format(5, "kwd") == "KWD 0.005"
      assert Money.format(4200, "sek") == "SEK 42.00"
    end
  end
end
