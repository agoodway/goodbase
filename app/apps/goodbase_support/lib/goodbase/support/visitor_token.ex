defmodule GoodBase.Support.VisitorToken do
  @moduledoc """
  Generates, signs, verifies, and hashes anonymous support visitor tokens, and
  derives deterministic friendly display labels from token hashes.
  """

  @cookie_name "_goodbase_support_visitor"
  @session_key "support_visitor_token"
  @salt "goodbase_support_visitor_v1"
  @max_age_seconds 180 * 86_400

  @doc "The cookie name storing the signed anonymous visitor token."
  @spec cookie_name() :: String.t()
  def cookie_name, do: @cookie_name

  @doc "The Phoenix session key holding the verified raw visitor token."
  @spec session_key() :: String.t()
  def session_key, do: @session_key

  @doc "Cookie lifetime in seconds (180 days)."
  @spec max_age_seconds() :: pos_integer()
  def max_age_seconds, do: @max_age_seconds

  @doc "Generates a fresh 32-byte URL-safe anonymous visitor token."
  @spec generate() :: String.t()
  def generate do
    32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end

  @doc "Returns the SHA-256 binary digest stored in `support_sessions.visitor_token_hash`."
  @spec hash(String.t()) :: binary()
  def hash(token) when is_binary(token), do: :crypto.hash(:sha256, token)

  @doc "Signs `token` for storage in the `_goodbase_support_visitor` cookie."
  @spec sign(String.t()) :: String.t()
  def sign(token) when is_binary(token) do
    Plug.Crypto.sign(secret_key_base(), @salt, token)
  end

  @doc "Verifies a signed cookie value, returning `{:ok, token}` or `:error`."
  @spec verify(term()) :: {:ok, String.t()} | :error
  def verify(signed) when is_binary(signed) and signed != "" do
    case Plug.Crypto.verify(secret_key_base(), @salt, signed, max_age: @max_age_seconds) do
      {:ok, token} when is_binary(token) and token != "" -> {:ok, token}
      _ -> :error
    end
  end

  def verify(_), do: :error

  @doc "Derives a deterministic friendly display label from a visitor token hash."
  @spec display_label(binary()) :: String.t()
  def display_label(<<num::unsigned-integer-size(16), _rest::binary>>) do
    code = 1000 + rem(num, 9000)
    "Visitor ##{code}"
  end

  def display_label(_), do: "Visitor"

  defp secret_key_base do
    GoodBaseWeb.Endpoint.config(:secret_key_base) ||
      raise ArgumentError, "GoodBaseWeb.Endpoint needs :secret_key_base"
  end
end
