defmodule GoodBase.Webhooks.Inbound.Verifiers.HeaderSecret do
  @moduledoc """
  Shared-secret custom header verifier (`<header>: <secret>`).
  """

  @doc "Verifies the configured header against active secrets."
  @spec verify(Plug.Conn.t(), [String.t()], map()) :: {:ok, map()} | {:error, atom()}
  def verify(conn, secrets, config) do
    header = Map.fetch!(config, "header")

    case Plug.Conn.get_req_header(conn, header) do
      [value | _] when value != "" ->
        if Enum.any?(secrets, &Plug.Crypto.secure_compare(value, &1)) do
          {:ok, %{}}
        else
          {:error, :invalid_signature}
        end

      _ ->
        {:error, :missing_headers}
    end
  end
end
