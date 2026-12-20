defmodule GoodBase.Templates.SMS do
  @moduledoc """
  GSM-7 vs UCS-2 encoding detection and SMS segment calculation.

  GSM-7 messages fit 160 septets in a single segment and 153 septets per
  segment when concatenated (extension characters such as `€` or `[` count as
  2 septets). Any character outside GSM-7 switches the message to UCS-2
  (UTF-16), which fits 70 code units in 1 segment and 67 per concatenated
  segment.
  """

  @gsm7_basic MapSet.new(
                String.to_charlist(
                  "@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡" <>
                    "ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà"
                )
              )

  @gsm7_extended MapSet.new(String.to_charlist("\f^{}\\[~]|€"))

  @type analysis :: %{
          encoding: :gsm7 | :ucs2,
          length: non_neg_integer(),
          segments: non_neg_integer(),
          per_segment: pos_integer(),
          remaining: non_neg_integer()
        }

  @doc """
  Analyzes an SMS `body` and returns its encoding (`:gsm7` or `:ucs2`),
  encoded unit length (septets for GSM-7, UTF-16 code units for UCS-2),
  segment count, characters per segment, and remaining capacity in the final
  segment.
  """
  @spec analyze(String.t()) :: analysis()
  def analyze(body) when is_binary(body) do
    codepoints = String.to_charlist(body)

    case gsm7_length(codepoints, 0) do
      {:ok, septets} ->
        build_analysis(:gsm7, septets, 160, 153)

      :ucs2 ->
        units = utf16_units(codepoints)
        build_analysis(:ucs2, units, 70, 67)
    end
  end

  defp gsm7_length([], acc), do: {:ok, acc}

  defp gsm7_length([cp | rest], acc) do
    cond do
      MapSet.member?(@gsm7_basic, cp) -> gsm7_length(rest, acc + 1)
      MapSet.member?(@gsm7_extended, cp) -> gsm7_length(rest, acc + 2)
      true -> :ucs2
    end
  end

  defp utf16_units(codepoints) do
    Enum.reduce(codepoints, 0, fn cp, acc ->
      acc + if(cp > 0xFFFF, do: 2, else: 1)
    end)
  end

  defp build_analysis(encoding, 0, single_limit, _multi_limit) do
    %{
      encoding: encoding,
      length: 0,
      segments: 0,
      per_segment: single_limit,
      remaining: single_limit
    }
  end

  defp build_analysis(encoding, length, single_limit, _multi_limit) when length <= single_limit do
    %{
      encoding: encoding,
      length: length,
      segments: 1,
      per_segment: single_limit,
      remaining: single_limit - length
    }
  end

  defp build_analysis(encoding, length, _single_limit, multi_limit) do
    segments = div(length + multi_limit - 1, multi_limit)
    remaining = segments * multi_limit - length

    %{
      encoding: encoding,
      length: length,
      segments: segments,
      per_segment: multi_limit,
      remaining: remaining
    }
  end
end
