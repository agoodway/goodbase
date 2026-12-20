defmodule GoodBase.SupportWeb.Widget do
  @moduledoc """
  `:root_body` component that mounts the sticky floating
  `GoodBase.SupportWeb.WidgetLive` on public and dashboard pages, while hiding
  it on `/admin/*` screens and during user impersonation.
  """
  use GoodBase.SupportWeb, :html

  alias GoodBase.Accounts.Scope
  alias GoodBaseWeb.ClientIP

  @doc "Renders the sticky support chat widget launcher when appropriate for the request."
  attr :conn, :any, required: true
  attr :current_scope, :map, default: nil
  attr :current_account, :map, default: nil

  @spec launcher(map()) :: Phoenix.LiveView.Rendered.t()
  def launcher(%{conn: conn, current_scope: scope, current_account: account} = assigns) do
    if show_widget?(conn, scope) do
      cookies = conn |> Plug.Conn.fetch_cookies() |> Map.get(:req_cookies, %{})
      ga_cookies = Map.take(cookies, ["_ga_good", "_ga_anon"])

      user_agent = conn |> Plug.Conn.get_req_header("user-agent") |> List.first()

      session = %{
        "current_account_id" => account && account.id,
        "start_path" => conn.request_path,
        "start_query" => conn.query_string,
        "user_agent" => user_agent,
        "client_ip" => conn |> ClientIP.resolve() |> ClientIP.to_string(),
        "ga_cookies" => ga_cookies
      }

      widget_conn = %{conn | private: Map.delete(conn.private, :phoenix_live_view)}
      assigns = assign(assigns, widget_conn: widget_conn, widget_session: session)

      ~H"""
      {live_render(@widget_conn, GoodBase.SupportWeb.WidgetLive,
        id: "support-widget",
        sticky: true,
        session: @widget_session
      )}
      """
    else
      ~H""
    end
  end

  defp show_widget?(conn, scope) do
    path = conn.request_path || ""
    not String.starts_with?(path, "/admin") and not Scope.impersonating?(scope)
  end
end
