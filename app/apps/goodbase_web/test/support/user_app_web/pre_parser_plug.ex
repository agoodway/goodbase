defmodule UserAppWeb.PreParserPlug do
  @moduledoc """
  Stand-in pre-parser plug for `GoodBaseWeb.Plugs.EndpointPlugs` tests.
  """
  @behaviour Plug

  import Plug.Conn

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["_test_pre_parser"]} = conn, opts) do
    {:ok, raw_body, conn} = read_body(conn)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{tag: opts[:tag], raw_body: raw_body}))
    |> halt()
  end

  def call(conn, opts) do
    put_resp_header(conn, "x-pre-parser-seen", to_string(opts[:tag] || "yes"))
  end
end
