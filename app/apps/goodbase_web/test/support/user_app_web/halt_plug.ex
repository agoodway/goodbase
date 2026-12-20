defmodule UserAppWeb.HaltPlug do
  @moduledoc "Test plug that halts the connection for `config :goodbase_web, :browser_plugs`."
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts),
    do: conn |> Plug.Conn.send_resp(418, "halted") |> Plug.Conn.halt()
end
