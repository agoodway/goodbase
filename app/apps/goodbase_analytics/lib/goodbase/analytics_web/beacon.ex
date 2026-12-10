defmodule GoodBase.AnalyticsWeb.Beacon do
  @moduledoc """
  The browser client's tracking endpoint at `/ga/t`, a pre-parser endpoint
  plug (`config :goodbase_web, :pre_parser_plugs`). It hands requests under
  that path to GoodAnalytics' tracking router, which parses the body itself,
  with the workspace already chosen; it passes every other request on.

  GoodAnalytics' beacon records into `conn.private[:workspace_id]` and,
  without one, into the `workspace_id` the payload names, so any page could
  write into any workspace. This plug always sets the app workspace, and the
  payload's `workspace_id` is never read.
  """
  @behaviour Plug

  import Plug.Conn

  alias GoodAnalytics.Core.Tracking.Router

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["ga", "t" | rest]} = conn, _opts) do
    %{conn | script_name: conn.script_name ++ ["ga", "t"], path_info: rest}
    |> put_private(:workspace_id, GoodBase.Analytics.app_workspace_id())
    |> Router.call(Router.init([]))
    |> halt()
  end

  def call(conn, _opts), do: conn
end
