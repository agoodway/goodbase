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

  Nothing is recorded for a session that impersonates a user, not even in the
  app workspace: support work is not the user's activity, and the
  superadmin's visitor would collect it. `GoodBase.AnalyticsWeb.Head` leaves
  the client out of those pages; this covers a tab that loaded it before the
  impersonation started. Such a request gets `204` and records nothing.

  A custom event sent from an account page, with
  `GoodAnalytics.track('custom', {event_name: 'chart_zoomed', properties: {...}})`,
  also gets a copy in that account's workspace. The account comes from the
  page's URL (`/dashboard/accounts/:slug/...`) and the user from the session,
  and the copy is made only when the user is a member of that account and the
  session impersonates no one. The session cookie is `SameSite=Lax`, so a
  beacon from another site carries no session and gets no copy.
  """
  @behaviour Plug

  import Plug.Conn

  alias GoodAnalytics.Core.Tracking.Router
  alias GoodBase.{AccountContext, Accounts, Analytics}
  alias GoodBase.Accounts.{Impersonation, Scope}
  alias GoodBaseWeb.ClientIP

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["ga", "t" | rest]} = conn, _opts) do
    token = session_token(conn)

    if Impersonation.open_for_session(token),
      do: conn |> send_resp(204, "") |> halt(),
      else: record(%{conn | script_name: conn.script_name ++ ["ga", "t"], path_info: rest}, token)
  end

  def call(conn, _opts), do: conn

  defp record(conn, token) do
    conn =
      conn
      |> put_private(:workspace_id, Analytics.app_workspace_id())
      |> Router.call(Router.init([]))
      |> halt()

    if conn.path_info == ["event"] and conn.status == 200 and
         conn.body_params["event_type"] == "custom",
       do: copy_to_account(conn, token, conn.body_params)

    conn
  end

  # This plug runs before the endpoint's Plug.Session, so it reads the
  # session cookie itself, with the endpoint's options.
  defp session_token(conn) do
    conn
    |> Plug.Session.call(Plug.Session.init(GoodBaseWeb.Endpoint.session_options()))
    |> fetch_session()
    |> get_session(:user_token)
  end

  defp copy_to_account(conn, token, params) do
    with {:ok, name, properties} <-
           Analytics.browser_event(params["event_name"], params["properties"]),
         {:ok, scope} <- account_scope(token, params["url"]) do
      Analytics.track_account_copy(scope, "custom", %{
        event_name: name,
        properties: properties,
        url: params["url"],
        user_agent: conn |> get_req_header("user-agent") |> List.first(),
        ip_address: conn |> ClientIP.resolve() |> ClientIP.to_string()
      })
    end
  end

  defp account_scope(token, url) do
    with ["dashboard", "accounts", slug | _rest] <- url_path(url),
         {user, _inserted_at} <- token && Accounts.get_user_by_session_token(token),
         {:ok, account} <- AccountContext.get_account_for_user_by_slug(user, slug) do
      {:ok, %{Scope.for_user(user) | account: account}}
    else
      _no_account -> :error
    end
  end

  defp url_path(url) when is_binary(url),
    do: String.split(URI.parse(url).path || "", "/", trim: true)

  defp url_path(_url), do: []
end
