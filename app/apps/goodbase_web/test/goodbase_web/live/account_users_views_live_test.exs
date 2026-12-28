defmodule GoodBaseWeb.AccountUsersViewsLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Repo
  alias GoodBase.Views

  setup :register_and_log_in_user

  defp join(%{user: user}, role) do
    account = account_fixture(%{name: "Acme Corp"})
    account_user_fixture(user, account, role)
    %{account: account, scope: account_scope_fixture(user, account)}
  end

  defp users_path(account), do: "/dashboard/accounts/#{account.slug}/users"

  defp admin_scope(account) do
    admin = user_fixture()
    account_user_fixture(admin, account, :admin)
    account_scope_fixture(admin, account)
  end

  defp view_attrs(attrs) do
    Map.merge(
      %{"filters" => %{}, "columns" => ["email", "roles", "joined"], "sort" => "email.asc"},
      attrs
    )
  end

  defp header?(view, label), do: has_element?(view, "#account-users-page thead th", label)

  describe "as a member" do
    setup ctx, do: join(ctx, :member)

    test "saves a personal view and reopens it with its columns and filter",
         %{conn: conn} = ctx do
      ada = user_fixture(%{email: "ada-#{System.unique_integer([:positive])}@example.com"})
      account_user_fixture(ada, ctx.account, :member)
      bob = user_fixture()
      account_user_fixture(bob, ctx.account, :member)

      {:ok, view, _html} =
        live(conn, users_path(ctx.account) <> "?edited=1&email=ilike.*ada*&cols=email,confirmed")

      assert has_element?(view, "#members-view-bar-modified")
      view |> element("#members-view-bar-save-as") |> render_click()
      refute has_element?(view, "#save-view-owner")

      view
      |> form("#save-view-form", %{"view" => %{"name" => "Ada only"}})
      |> render_submit()

      {:ok, %{personal: [saved], account: []}} = Views.list_views(ctx.scope, "members")
      assert_patch(view, users_path(ctx.account) <> "?view=#{saved.id}")

      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "?view=#{saved.id}")
      assert header?(view, "Email") and header?(view, "Confirmed")
      refute header?(view, "Roles") or header?(view, "Joined")
      refute has_element?(view, "#members-view-bar-modified")
      assert render(element(view, "#account-users")) =~ ada.email
      assert render(element(view, "#account-users-count")) =~ "1 matching user"
      refute render(element(view, "#account-users")) =~ bob.email
      assert has_element?(view, "#members-views-personal-members-view-#{saved.id}", "Ada only")
    end

    test "the filter bar and a sort header patch the URL", %{conn: conn} = ctx do
      path = users_path(ctx.account)
      {:ok, view, _html} = live(conn, path)

      view
      |> element("#add-filter-email")
      |> render_hook("add_filter", %{"field" => "email"})

      view
      |> element("#filter-value-form-email")
      |> render_change(%{"filter" => %{"email" => "ada"}})

      filtered = %{"edited" => "1", "email" => "ilike.*ada*"}
      # The bar changes the URL from a message to the page, so wait for the page.
      render(view)
      assert_patch(view, path <> "?" <> URI.encode_query(filtered))
      assert has_element?(view, "#members-view-bar-modified")

      view |> element("#account-users-page thead a", "Email") |> render_click()
      sorted = Map.put(filtered, "sort", "email.desc")
      assert_patch(view, path <> "?" <> URI.encode_query(sorted))
      assert has_element?(view, ~s|#account-users-page th[aria-sort="descending"]|, "Email")
    end

    test "filters by locked and active status", %{conn: conn} = ctx do
      locked_user = user_fixture()
      locked_au = account_user_fixture(locked_user, ctx.account, :member)
      owner = user_fixture()
      account_user_fixture(owner, ctx.account, :owner)
      owner_scope = account_scope_fixture(owner, ctx.account)
      {:ok, _} = GoodBase.Accounts.lock_account_member(owner_scope, locked_au.id)

      {:ok, locked_view, _} = live(conn, users_path(ctx.account) <> "?edited=1&status=eq.locked")
      assert render(element(locked_view, "#account-users")) =~ locked_user.email
      refute render(element(locked_view, "#account-users")) =~ ctx.user.email
      assert render(element(locked_view, "#account-users-count")) =~ "1 matching user"

      {:ok, active_view, _} = live(conn, users_path(ctx.account) <> "?edited=1&status=eq.active")
      assert render(element(active_view, "#account-users")) =~ ctx.user.email
      refute render(element(active_view, "#account-users")) =~ locked_user.email
      assert render(element(active_view, "#account-users-count")) =~ "2 matching users"
    end

    test "a forged save for everyone changes nothing", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "?edited=1&cols=email")

      html =
        render_hook(view, "save_view_as", %{"view" => %{"name" => "Shared", "owner" => "account"}})

      assert html =~ "Only admins can change views shared with everyone."
      assert {:ok, %{account: [], personal: []}} = Views.list_views(ctx.scope, "members")
    end

    test "sees an account view appear without reloading", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, users_path(ctx.account))

      {:ok, shared} =
        Views.create_view(
          admin_scope(ctx.account),
          "members",
          view_attrs(%{"name" => "Admins", "owner" => "account"})
        )

      assert has_element?(view, "#members-views-account-members-view-#{shared.id}", "Admins")
    end

    test "a repeated or unknown column in the URL is repaired", %{conn: conn} = ctx do
      repaired = users_path(ctx.account) <> "?cols=email&edited=1"

      assert {:error, {:live_redirect, %{to: ^repaired}}} =
               live(conn, users_path(ctx.account) <> "?cols=bogus,email,email")

      {:ok, view, _html} = live(conn, repaired)
      assert header?(view, "Email")
      refute header?(view, "Roles") or header?(view, "Joined")
    end

    test "a view filtered by a deleted role says the filter was left out", %{conn: conn} = ctx do
      role = role_fixture(ctx.account)

      {:ok, saved} =
        Views.create_view(
          ctx.scope,
          "members",
          view_attrs(%{"name" => "By role", "filters" => %{"role" => "eq.#{role.id}"}})
        )

      Repo.delete!(role)

      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "?view=#{saved.id}")

      assert has_element?(view, "#members-view-dropped", "the Role filter")
      assert render(element(view, "#account-users")) =~ ctx.user.email
    end

    test "a view the member doesn't see falls back to the default view", %{conn: conn} = ctx do
      path = users_path(ctx.account)

      assert {:error, {:live_redirect, %{to: ^path, flash: flash}}} =
               live(conn, path <> "?view=#{Ecto.UUID.generate()}")

      assert flash["error"] =~ "That view no longer exists"
    end
  end

  describe "as an admin" do
    setup ctx, do: join(ctx, :admin)

    test "saves a view for everyone", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "?edited=1&cols=email")
      view |> element("#members-view-bar-save-as") |> render_click()
      assert has_element?(view, "#save-view-owner")

      view
      |> form("#save-view-form", %{"view" => %{"name" => "Emails", "owner" => "account"}})
      |> render_submit()

      assert {:ok, %{account: [%{name: "Emails"}], personal: []}} =
               Views.list_views(ctx.scope, "members")
    end

    test "deletes an account view after confirming", %{conn: conn} = ctx do
      {:ok, shared} =
        Views.create_view(
          ctx.scope,
          "members",
          view_attrs(%{"name" => "Admins", "owner" => "account"})
        )

      {:ok, view, _html} = live(conn, users_path(ctx.account))
      view |> element("#members-manage-views-delete-#{shared.id}") |> render_click()
      assert has_element?(view, "#delete-view", "Admins")
      assert {:ok, %{account: [_shared]}} = Views.list_views(ctx.scope, "members")

      view |> element("#delete-view-confirm") |> render_click()

      refute has_element?(view, "#delete-view")
      refute has_element?(view, "#members-views-account-members-view-#{shared.id}")
      assert {:ok, %{account: []}} = Views.list_views(ctx.scope, "members")
    end

    test "deletes a personal view at once", %{conn: conn} = ctx do
      {:ok, mine} = Views.create_view(ctx.scope, "members", view_attrs(%{"name" => "Mine"}))

      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "?view=#{mine.id}")
      view |> element("#members-manage-views-delete-#{mine.id}") |> render_click()

      refute has_element?(view, "#delete-view")
      assert_patch(view, users_path(ctx.account))
      assert {:ok, %{personal: []}} = Views.list_views(ctx.scope, "members")
    end
  end
end
