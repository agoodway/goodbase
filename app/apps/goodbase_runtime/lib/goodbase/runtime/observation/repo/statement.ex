defmodule GoodBase.Runtime.Observation.Repo.Statement do
  @moduledoc false

  @operations ~w(SELECT INSERT UPDATE DELETE BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE)

  defguardp is_blank(byte) when byte in 0x09..0x0D or byte == ?\s
  defguardp is_letter(byte) when byte in ?a..?z or byte in ?A..?Z

  # ASCII that can neither be nor start an ambiguity: all but NUL, "-", "/" and ";".
  @plain List.to_tuple(for byte <- 0..255, do: byte in 0x01..0x7F and byte not in [?-, ?/, ?;])
  defguardp is_plain(byte) when elem(@plain, byte)

  @doc """
  Returns a recognized leading SQL keyword in uppercase. Falls back to `"other"`
  for ambiguous or unsupported input and statements over 16 KiB.
  """
  @spec operation(term()) :: binary()
  def operation(sql) when is_binary(sql) and byte_size(sql) in 1..16_384 do
    sql = skip_blank(sql)
    size = word_size(sql, 0)
    <<word::binary-size(^size), rest::binary>> = sql

    with true <- boundary?(rest),
         operation when is_binary(operation) <- keyword(word),
         false <- operation == "SELECT" and empty?(rest),
         true <- unambiguous?(rest) do
      operation
    else
      _ -> "other"
    end
  end

  def operation(_), do: "other"

  # Returns a literal, so no result can keep the SQL binary alive.
  for operation <- @operations do
    defp known(unquote(operation)), do: unquote(operation)
  end

  defp known(_), do: nil

  # Ecto sends each keyword in one case, so only mixed case and unknown words are converted.
  for operation <- @operations, word <- [operation, String.downcase(operation, :ascii)] do
    defp keyword(unquote(word)), do: unquote(operation)
  end

  defp keyword(word), do: known(String.upcase(word, :ascii))

  defp skip_blank(<<byte, rest::binary>>) when is_blank(byte), do: skip_blank(rest)
  defp skip_blank(rest), do: rest

  defp word_size(<<byte, rest::binary>>, size) when is_letter(byte), do: word_size(rest, size + 1)
  defp word_size(_, size), do: size

  defp boundary?(<<byte, _::binary>>), do: is_blank(byte) or byte in [?(, ?;]
  defp boundary?(<<>>), do: true

  defp empty?(<<byte, rest::binary>>) when is_blank(byte), do: empty?(rest)
  defp empty?(<<byte, _::binary>>), do: byte == ?;
  defp empty?(<<>>), do: true

  # One pass checks UTF-8 validity and rejects comments, NUL and a second statement.
  # This runs for every query: four plain bytes at a time is about twice as fast as one.
  defp unambiguous?(<<a, b, c, d, rest::binary>>)
       when is_plain(a) and is_plain(b) and is_plain(c) and is_plain(d),
       do: unambiguous?(rest)

  defp unambiguous?(<<byte, rest::binary>>) when is_plain(byte), do: unambiguous?(rest)
  defp unambiguous?(<<"--", _::binary>>), do: false
  defp unambiguous?(<<"/*", _::binary>>), do: false
  defp unambiguous?(<<0, _::binary>>), do: false
  defp unambiguous?(<<?;, rest::binary>>), do: skip_blank(rest) == <<>>
  defp unambiguous?(<<_::utf8, rest::binary>>), do: unambiguous?(rest)
  defp unambiguous?(rest), do: rest == <<>>
end
