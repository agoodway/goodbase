defmodule GoodBase.Webhooks.Inbound.Verifiers.Bearer do
  @moduledoc """
  Shared-secret Bearer token verifier (`Authorization: Bearer <secret>`).

  The scheme is case-insensitive. Spaces around the token and around a stored
  secret are ignored, so a blank secret never matches.
  """

  alias GoodBaseWeb.BearerToken

  @doc "Verifies the request's `Authorization: Bearer` token against active secrets."
  @spec verify(Plug.Conn.t(), [String.t()]) :: {:ok, map()} | {:error, atom()}
  def verify(conn, secrets) do
    case BearerToken.fetch(conn) do
      {:ok, token} ->
        if Enum.any?(secrets, &Plug.Crypto.secure_compare(token, String.trim(&1))) do
          {:ok, %{}}
        else
          {:error, :invalid_signature}
        end

      :missing ->
        {:error, :missing_headers}

      :invalid ->
        {:error, :invalid_signature}
    end
  end
end
