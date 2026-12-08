defmodule GoodBaseWeb.Plugs.OauthCors do
  @moduledoc """
  CORS for OAuth discovery, DCR, and token so a browser Inspector can connect.
  """

  @behaviour Plug

  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{method: "OPTIONS"} = conn, _opts) do
    conn
    |> put_cors()
    |> send_resp(200, "")
    |> halt()
  end

  def call(conn, _opts), do: put_cors(conn)

  defp put_cors(conn) do
    conn
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("access-control-allow-headers", "content-type, authorization")
    |> put_resp_header("access-control-allow-methods", "GET, POST, OPTIONS")
  end
end
