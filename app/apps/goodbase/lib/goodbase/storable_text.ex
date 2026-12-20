defmodule GoodBase.StorableText do
  @moduledoc """
  Checks text a person typed before it reaches PostgreSQL, which raises on
  invalid UTF-8, on a NUL character and on text longer than its column.

  Length is counted in code points, as PostgreSQL and OpenAPI's `maxLength`
  count it. One visible character, such as an emoji, can be several.
  """
  import Ecto.Changeset

  @doc "Whether PostgreSQL can store `text`."
  @spec storable?(String.t()) :: boolean()
  def storable?(text), do: String.valid?(text) and not String.contains?(text, <<0>>)

  @doc "Whether `text` has at most `max` code points."
  @spec fits?(String.t(), pos_integer()) :: boolean()
  def fits?(text, max), do: length(String.codepoints(text)) <= max

  @doc "Adds an error when the changed `field` cannot be stored or has more than `max` code points."
  @spec validate(Ecto.Changeset.t(), atom(), pos_integer()) :: Ecto.Changeset.t()
  def validate(changeset, field, max) do
    changeset
    |> validate_length(field, max: max, count: :codepoints)
    |> validate_change(field, fn ^field, text ->
      if storable?(text), do: [], else: [{field, "has characters that cannot be stored"}]
    end)
  end
end
