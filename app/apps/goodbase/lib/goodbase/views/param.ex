defmodule GoodBase.Views.Param do
  @moduledoc """
  The value types of LiveFilter-serialized list parameters, shared by a
  page's URL and the filters its saved views may hold
  (`GoodBase.Views.Page.filters/0`), so a URL and a saved view accept the
  same values:

    * `:boolean` - `is.true` or `is.false`
    * `:uuid` - `eq.<uuid>`
    * `{:order, fields}` - `field.asc` or `field.desc`, with an optional
      nulls placement
    * `{:integer, min, max}` - a decimal integer (`max` `nil` for none)
    * `{:pattern, regex}` - a whole value the regex matches, at most 600
      bytes, for values such as a definition key or a cursor
    * `{:text, max}` - free text such as a search term: valid UTF-8 without
      NUL, not blank, and at most `max` Unicode scalar values once trimmed

  Only strings are valid values; anything else is not.
  """

  @type type ::
          :boolean
          | :uuid
          | {:order, [String.t()]}
          | {:integer, integer(), integer() | nil}
          | {:pattern, Regex.t()}
          | {:text, pos_integer()}

  @type allow :: [{String.t(), type()}]

  @doc "Whether `value` is a string of `type`."
  @spec valid?(type(), term()) :: boolean()
  def valid?(type, value) when is_binary(value), do: valid_string?(type, value)
  def valid?(_type, _value), do: false

  @doc """
  Whether `key` is in `allow` and `value` is a string of its type
  (`valid?/2`).
  """
  @spec allowed?(allow(), term(), term()) :: boolean()
  def allowed?(allow, key, value) when is_binary(key) do
    case List.keyfind(allow, key, 0) do
      {^key, type} -> valid?(type, value)
      nil -> false
    end
  end

  def allowed?(_allow, _key, _value), do: false

  defp valid_string?(:boolean, value), do: value in ["is.true", "is.false"]

  defp valid_string?(:uuid, "eq." <> id),
    do: byte_size(id) == 36 and match?({:ok, _}, Ecto.UUID.cast(id))

  defp valid_string?(:uuid, _value), do: false

  defp valid_string?({:order, fields}, value) do
    case String.split(value, ".") do
      [field, direction | nulls] ->
        field in fields and direction in ["asc", "desc"] and
          nulls in [[], ["nullsfirst"], ["nullslast"]]

      _other ->
        false
    end
  end

  defp valid_string?({:integer, min, max}, value) do
    with true <- Regex.match?(~r/\A[0-9]{1,9}\z/, value) do
      int = String.to_integer(value)
      int >= min and (is_nil(max) or int <= max)
    end
  end

  defp valid_string?({:pattern, regex}, value),
    do: byte_size(value) <= 600 and Regex.match?(regex, value)

  defp valid_string?({:text, max}, value) do
    String.valid?(value) and not String.contains?(value, <<0>>) and
      length(String.codepoints(String.trim(value))) in 1..max//1
  end
end
