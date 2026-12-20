defmodule GoodBaseWeb.Api.V1.AccountProfiles.Response do
  @moduledoc false
  import Plug.Conn
  import Phoenix.Controller, only: [json: 2]

  @doc "Render a private response with stable validation and stale-preview errors."
  def send_result(conn, result) do
    conn |> put_resp_header("cache-control", "private, no-store") |> respond(result)
  end

  defp respond(conn, {:ok, data}), do: json(conn, data)
  defp respond(conn, {:error, {code, _}}) when is_atom(code), do: respond(conn, {:error, code})

  defp respond(conn, {:error, code}) when is_atom(code) do
    status =
      case code do
        :unauthorized -> 403
        :not_found -> 404
        :stale_preview -> 409
        _ -> 422
      end

    conn |> put_status(status) |> json(%{errors: %{detail: Atom.to_string(code), code: code}})
  end

  defp respond(conn, _), do: respond(conn, {:error, :invalid_input})
end
