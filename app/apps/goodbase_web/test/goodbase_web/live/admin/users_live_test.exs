defmodule GoodBaseWeb.Admin.UsersLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  test "non-superadmins get a 404", %{conn: conn} do
    %{conn: conn} = register_and_log_in_user(%{conn: conn})
    assert_error_sent 404, fn -> get(conn, ~p"/admin/users") end
  end

  describe "page" do
    setup :register_and_log_in_superadmin

    setup do
      tag = "adm#{System.unique_integer([:positive])}"
      jordan = user_fixture(%{email: "jordan.#{tag}@example.com"})
      sam = user_fixture(%{email: "sam.#{tag}@example.com"})
      operator = superadmin_fixture(%{email: "ops.#{tag}@example.com"})
      account_user_fixture(jordan, account_fixture(), :member)

      %{tag: tag, jordan: jordan, sam: sam, operator: operator}
    end

    test "filters by email and offers Impersonate on users who aren't superadmins", c do
      {:ok, view, _html} = live(c.conn, ~p"/admin/users?email=ilike.#{c.tag}")

      assert has_element?(view, "#admin-user-#{c.jordan.id}", c.jordan.email)
      assert has_element?(view, "#admin-user-#{c.jordan.id} [data-role=accounts]", "1")

      assert has_element?(
               view,
               ~s|#impersonate-#{c.jordan.id}[aria-label="Impersonate #{c.jordan.email}"]|
             )

      assert has_element?(view, "#admin-user-#{c.operator.id}")
      refute has_element?(view, "#impersonate-#{c.operator.id}")
      refute has_element?(view, "#impersonate-#{c.user.id}")

      {:ok, view, _html} = live(c.conn, ~p"/admin/users?email=ilike.jordan.#{c.tag}")
      refute has_element?(view, "#admin-user-#{c.sam.id}")

      {:ok, view, _html} = live(c.conn, ~p"/admin/users?email=ilike.nobody-#{c.tag}")
      assert has_element?(view, "#admin-users-empty")
    end

    test "confirming posts the start to the controller", c do
      {:ok, view, _html} = live(c.conn, ~p"/admin/users?email=ilike.#{c.tag}")

      view |> element("#impersonate-#{c.jordan.id}") |> render_click()
      view |> element("#confirm-impersonate-user-confirm") |> render_click()
      conn = follow_trigger_action(form(view, "#impersonate-form"), c.conn)

      assert redirected_to(conn) == ~p"/dashboard"
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ c.jordan.email
    end
  end
end
