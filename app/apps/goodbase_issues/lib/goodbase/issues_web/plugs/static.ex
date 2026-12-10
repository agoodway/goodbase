defmodule GoodBase.IssuesWeb.Plugs.Static do
  @moduledoc """
  Pre-parser endpoint plug serving `apps/goodbase_issues/priv/static/js` under
  `/gi/js`.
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
  def call(conn, opts), do: Plug.Static.call(conn, opts)
end
