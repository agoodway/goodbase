defmodule GoodBase.SupportWeb.VisitorCookiePlugTest do
  use GoodBase.SupportWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBase.Support.VisitorToken
  alias GoodBase.SupportWeb.VisitorCookiePlug

  defp base_conn do
    build_conn()
    |> init_test_session(%{})
  end

  test "mints a signed HttpOnly cookie and stores raw token in session for signed-out visitors" do
    conn = VisitorCookiePlug.call(base_conn(), [])
    cookie_name = VisitorToken.cookie_name()

    cookie = conn.resp_cookies[cookie_name]
    assert cookie != nil
    assert cookie.http_only == true
    assert cookie.same_site == "Lax"

    token = get_session(conn, VisitorToken.session_key())
    assert is_binary(token)
    assert {:ok, ^token} = VisitorToken.verify(cookie.value)
  end

  test "reuses an existing valid cookie without re-issuing it" do
    existing = VisitorToken.generate()
    signed = VisitorToken.sign(existing)

    conn =
      base_conn()
      |> put_req_cookie(VisitorToken.cookie_name(), signed)
      |> VisitorCookiePlug.call([])

    assert get_session(conn, VisitorToken.session_key()) == existing
    refute Map.has_key?(conn.resp_cookies, VisitorToken.cookie_name())
  end

  test "replaces a tampered cookie with a fresh signed token" do
    conn =
      base_conn()
      |> put_req_cookie(VisitorToken.cookie_name(), "not-a-valid-token")
      |> VisitorCookiePlug.call([])

    token = get_session(conn, VisitorToken.session_key())
    assert is_binary(token)

    assert {:ok, ^token} =
             VisitorToken.verify(conn.resp_cookies[VisitorToken.cookie_name()].value)
  end

  test "does not mint a cookie for signed-in users and clears any leftover visitor cookie" do
    user = user_fixture()
    existing = VisitorToken.generate()

    conn =
      base_conn()
      |> assign(:current_scope, Scope.for_user(user))
      |> put_req_cookie(VisitorToken.cookie_name(), VisitorToken.sign(existing))
      |> VisitorCookiePlug.call([])

    assert get_session(conn, VisitorToken.session_key()) == nil
    assert conn.resp_cookies[VisitorToken.cookie_name()].max_age == 0
  end
end
