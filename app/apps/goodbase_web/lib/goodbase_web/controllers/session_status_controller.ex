defmodule GoodBaseWeb.SessionStatusController do
  @moduledoc """
  Optional browser session hint for public sites in :session_status_origins.
  Credentialed CORS is limited to this read-only endpoint.
  """
  use GoodBaseWeb, :controller

  @doc "Returns session presence without disclosing the user or account."
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, _params) do
    origins = Application.get_env(:goodbase_web, :session_status_origins, [])

    conn =
      conn
      |> put_secure_browser_headers()
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("vary", "Origin")

    case get_req_header(conn, "origin") do
      _ when origins == [] -> send_resp(conn, 404, "")
      [] -> status(conn)
      [origin] when origin not in ["null", "*"] -> cross_origin(conn, origin, origins)
      _ -> send_resp(conn, 403, "")
    end
  end

  defp cross_origin(conn, origin, origins) do
    if origin in origins do
      conn
      |> put_resp_header("access-control-allow-origin", origin)
      |> put_resp_header("access-control-allow-credentials", "true")
      |> status()
    else
      send_resp(conn, 403, "")
    end
  end

  defp status(conn) do
    conn = conn |> fetch_session() |> GoodBaseWeb.UserAuth.fetch_current_scope_for_user([])
    json(conn, %{authenticated: match?(%{user: %{}}, conn.assigns.current_scope)})
  end
end
