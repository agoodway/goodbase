defmodule GoodBase.SupportWeb.VisitorCookiePlug do
  @moduledoc """
  Browser plug registered under `config :goodbase_web, :browser_plugs` that
  maintains a signed `HttpOnly` anonymous visitor cookie
  (`_goodbase_support_visitor`) for signed-out visitors and copies the verified
  raw token into the Phoenix session so `GoodBase.SupportWeb.WidgetLive` can
  read it on mount.

  Signed-in users never receive a new anonymous cookie; any stale cookie left
  over from before login is cleared.
  """
  @behaviour Plug

  import Plug.Conn

  alias GoodBase.Accounts.Scope
  alias GoodBase.Support.VisitorToken

  @impl Plug
  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @impl Plug
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(conn, _opts) do
    conn = fetch_cookies(conn)
    cookie_name = VisitorToken.cookie_name()
    session_key = VisitorToken.session_key()

    case conn.assigns[:current_scope] do
      %Scope{user: %{id: _id}} ->
        conn = delete_session(conn, session_key)

        if Map.has_key?(conn.req_cookies, cookie_name) do
          delete_resp_cookie(conn, cookie_name, cookie_options(conn))
        else
          conn
        end

      _signed_out ->
        case VisitorToken.verify(conn.req_cookies[cookie_name]) do
          {:ok, token} ->
            put_session(conn, session_key, token)

          :error ->
            token = VisitorToken.generate()
            signed = VisitorToken.sign(token)

            conn
            |> put_resp_cookie(cookie_name, signed, cookie_options(conn))
            |> put_session(session_key, token)
        end
    end
  end

  defp cookie_options(conn) do
    [
      http_only: true,
      same_site: "Lax",
      secure: conn.scheme == :https,
      max_age: VisitorToken.max_age_seconds(),
      path: "/"
    ]
  end
end
