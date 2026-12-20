defmodule GoodBase.Credentials.Token do
  @moduledoc """
  The shape shared by service account and admin API tokens: a configured
  prefix, then 32 random bytes in URL-safe Base64.
  """
  import Ecto.Changeset

  @random_format ~r/\A[A-Za-z0-9_-]{43}\z/
  @random_size 43
  @shown_random 9

  @doc "Generates a token that starts with `prefix`."
  @spec generate(String.t()) :: String.t()
  def generate(prefix),
    do: prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  @doc "Whether the value is `prefix` followed by a full random part."
  @spec format?(term(), String.t()) :: boolean()
  def format?(token, prefix) when is_binary(token) do
    size = byte_size(prefix)

    case token do
      <<^prefix::binary-size(^size), random::binary>> -> Regex.match?(@random_format, random)
      _ -> false
    end
  end

  def format?(_, _), do: false

  @doc "The part of a token kept in the clear, to tell credentials apart."
  @spec shown(String.t()) :: String.t()
  def shown(token),
    do: binary_part(token, 0, byte_size(token) - @random_size + @shown_random)

  @doc "Hashes a token for storage and lookup."
  @spec hash(String.t()) :: String.t()
  def hash(token), do: :sha256 |> :crypto.hash(token) |> Base.encode64()

  @doc "Replaces every token that starts with one of `prefixes`, whole or cut short, in `text`."
  @spec scrub(String.t(), [String.t()], String.t()) :: String.t()
  def scrub(text, prefixes, replacement) do
    if String.contains?(text, prefixes) do
      names = Enum.map_join(prefixes, "|", &Regex.escape/1)
      # Longer than the part that is stored in the clear.
      pattern = Regex.compile!("(?:#{names})[A-Za-z0-9_-]{#{@shown_random + 1},}")
      String.replace(text, pattern, replacement)
    else
      text
    end
  end

  @doc "Rejects a changed time that is not in the future."
  @spec validate_future(Ecto.Changeset.t(), atom()) :: Ecto.Changeset.t()
  def validate_future(changeset, field) do
    validate_change(changeset, field, fn ^field, time ->
      if DateTime.after?(time, DateTime.utc_now()),
        do: [],
        else: [{field, "must be in the future"}]
    end)
  end
end
