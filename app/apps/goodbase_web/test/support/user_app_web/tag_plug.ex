defmodule UserAppWeb.TagPlug do
  @moduledoc "Test plug for `config :goodbase_web, :browser_plugs`."
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts),
    do: Plug.Conn.put_resp_header(conn, "x-browser-plug", opts[:val] || "ok")
end
