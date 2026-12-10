defmodule GoodBase.Webhooks.Inbound.Verifiers.Bearer do
  @moduledoc """
  Shared-secret Bearer token verifier (`Authorization: Bearer <secret>`).
  """

  @doc "Verifies the request's `Authorization: Bearer` token against active secrets."
  @spec verify(Plug.Conn.t(), [String.t()]) :: {:ok, map()} | {:error, atom()}
  def verify(conn, secrets) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> token] when token != "" ->
        if Enum.any?(secrets, &Plug.Crypto.secure_compare(token, &1)) do
          {:ok, %{}}
        else
          {:error, :invalid_signature}
        end

      [] ->
        {:error, :missing_headers}

      _other ->
        {:error, :invalid_signature}
    end
  end
end
