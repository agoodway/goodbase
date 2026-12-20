defmodule GoodBase.IssuesWeb.Plugs.Static do
  @moduledoc """
  Pre-parser endpoint plug serving `apps/goodbase_issues/priv/static/js` under
  `/gi/js`.

  Short-circuits immediately for non-`/gi/js` paths; `GoodBaseWeb.Plugs.EndpointPlugs`
  caches the initialized `Plug.Static` options via `GoodBaseWeb.Plugs.PlugCache`.
  """
  @behaviour Plug

  @impl Plug
  def init(_opts) do
    Plug.Static.init(
      at: "/gi/js",
      from: {:goodbase_issues, "priv/static/js"},
      gzip: false,
      only: ~w(reporter.js)
    )
  end

  @impl Plug
  def call(%Plug.Conn{path_info: ["gi", "js" | _rest]} = conn, static_opts) do
    Plug.Static.call(conn, static_opts)
  end

  def call(conn, _static_opts), do: conn
end
