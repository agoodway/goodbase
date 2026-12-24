defmodule GoodBaseWeb.UserAuthSuperadminTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts.Scope
  alias GoodBaseWeb.{NotFoundError, UserAuth}
  alias Phoenix.LiveView.Socket

  defp conn_for(conn, user), do: Plug.Conn.assign(conn, :current_scope, Scope.for_user(user))

  defp socket_for(user),
    do: %Socket{assigns: %{__changed__: %{}, current_scope: Scope.for_user(user)}}

  test "NotFoundError renders as a 404" do
    assert Plug.Exception.status(%NotFoundError{}) == 404
    assert Exception.message(%NotFoundError{}) == "Not found"
  end

  describe "require_superadmin/2" do
    test "raises NotFoundError for a signed-in user without the flag", %{conn: conn} do
      assert_raise NotFoundError, fn ->
        UserAuth.require_superadmin(conn_for(conn, user_fixture()), [])
      end
    end

    test "raises NotFoundError when nobody is signed in", %{conn: conn} do
      assert_raise NotFoundError, fn ->
        UserAuth.require_superadmin(Plug.Conn.assign(conn, :current_scope, nil), [])
      end
    end

    test "passes a superadmin through unhalted", %{conn: conn} do
      conn = UserAuth.require_superadmin(conn_for(conn, superadmin_fixture()), [])
      refute conn.halted
      refute conn.status
    end
  end

  describe "on_mount :require_superadmin" do
    test "raises NotFoundError for a user without the flag" do
      assert_raise NotFoundError, fn ->
        UserAuth.on_mount(:require_superadmin, %{}, %{}, socket_for(user_fixture()))
      end
    end

    test "continues for a superadmin" do
      socket = socket_for(superadmin_fixture())
      assert {:cont, ^socket} = UserAuth.on_mount(:require_superadmin, %{}, %{}, socket)
    end
  end
end
