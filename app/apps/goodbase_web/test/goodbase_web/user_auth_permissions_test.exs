defmodule GoodBaseWeb.UserAuthPermissionsTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import Ecto.Query
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts.AccountUser
  alias GoodBase.Authorization
  alias GoodBase.Authorization.AccountUserRole
  alias GoodBase.Repo

  setup :register_and_log_in_user

  setup %{user: user} do
    account = account_fixture(%{name: "Acme Corp"})
    %{account: account, user: user}
  end

  describe "account pages" do
    test "the dashboard gets a loaded scope", %{conn: conn, user: user, account: account} do
      account_user_fixture(user, account, :admin)

      conn = get(conn, ~p"/dashboard/accounts/#{account.slug}")

      scope = conn.assigns.current_scope
      assert scope.account.id == account.id
      assert scope.account_user.user_id == user.id
      assert "roles:manage" in scope.permissions
      assert conn.assigns.current_account.id == account.id
    end

    test "a member with no roles can open the dashboard without permission-gated navigation", %{
      conn: conn,
      user: user,
      account: account
    } do
      account_user = account_user_fixture(user, account, :member)
      Repo.delete_all(from(r in AccountUserRole, where: r.account_user_id == ^account_user.id))

      {:ok, view, _html} = live(conn, ~p"/dashboard/accounts/#{account.slug}")

      assert has_element?(view, "#dashboard-account-name", "Acme Corp")
      refute has_element?(view, "#sidebar-account-users")
      refute has_element?(view, "#sidebar-account-roles")
      refute has_element?(view, "#dashboard-service-accounts")
    end

    test "a user outside the account is still sent to /dashboard", %{conn: conn, account: account} do
      assert {:error, {:redirect, %{to: "/dashboard"}}} =
               live(conn, ~p"/dashboard/accounts/#{account.slug}")

      conn = get(conn, ~p"/dashboard/accounts/#{account.slug}")
      assert redirected_to(conn) == "/dashboard"
    end
  end

  describe "live refresh on the dashboard" do
    test "a role change leaves the page up and updates permission-gated UI", %{
      conn: conn,
      user: user,
      account: account
    } do
      account_user_fixture(user, account, :admin)
      owner = user_fixture()
      account_user_fixture(owner, account, :owner)
      owner_scope = GoodBase.AuthorizationFixtures.account_scope_fixture(owner, account)
      admin_role = Authorization.template_role(account.id, "admin")

      {:ok, view, _html} = live(conn, ~p"/dashboard/accounts/#{account.slug}")
      assert has_element?(view, "#sidebar-account-users")
      assert has_element?(view, "#sidebar-account-roles")

      assert {:ok, _} =
               Authorization.update_role(owner_scope, admin_role.id, %{
                 permissions: ["members:view"]
               })

      assert has_element?(view, "#dashboard-account-name", "Acme Corp")
      assert has_element?(view, "#sidebar-account-users")
      refute has_element?(view, "#sidebar-account-roles")
    end

    test "losing the membership redirects to /dashboard", %{
      conn: conn,
      user: user,
      account: account
    } do
      account_user = account_user_fixture(user, account, :member)

      {:ok, view, _html} = live(conn, ~p"/dashboard/accounts/#{account.slug}")

      Repo.delete!(Repo.get!(AccountUser, account_user.id))

      Phoenix.PubSub.broadcast(
        GoodBase.PubSub,
        Authorization.permissions_topic(account.id),
        {:permissions_changed, account.id}
      )

      assert_redirect(view, ~p"/dashboard")
    end
  end
end
