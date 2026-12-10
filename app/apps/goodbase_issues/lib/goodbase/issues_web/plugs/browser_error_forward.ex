defmodule GoodBase.IssuesWeb.Plugs.BrowserErrorForward do
  @moduledoc """
  Pre-parser endpoint plug that forwards `/gi/errors/*` requests to
  `GoodBase.IssuesWeb.BrowserErrorRouter` before `Plug.Parsers` consumes the
  raw request body.
  """
  @behaviour Plug

  alias GoodBase.IssuesWeb.BrowserErrorRouter

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["gi", "errors" | rest]} = conn, _opts) do
    forwarded = %{
      conn
      | script_name: conn.script_name ++ ["gi", "errors"],
        path_info: rest
    }

    forwarded
    |> BrowserErrorRouter.call(BrowserErrorRouter.init([]))
    |> Plug.Conn.halt()
  end

  def call(conn, _opts), do: conn
end
