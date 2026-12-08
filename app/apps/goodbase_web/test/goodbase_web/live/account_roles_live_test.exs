defmodule GoodBaseWeb.AccountRolesLiveTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Authorization
  alias GoodBase.Authorization.{Catalog, Role, RolePermission}
  alias GoodBase.Repo

  setup :register_and_log_in_user

  defp join(%{user: user}, role) do
    account = account_fixture(%{name: "Acme Corp"})
    %{account: account, membership: account_user_fixture(user, account, role)}
  end

  defp roles_path(account), do: "/dashboard/accounts/#{account.slug}/roles"
  defp role(account, key), do: Authorization.template_role(account.id, key)

  defp owner_scope(account) do
    user = user_fixture()
    account_user_fixture(user, account, :owner)
    account_scope_fixture(user, account)
  end

  defp fresh(scope, id) do
    {:ok, role} = Authorization.get_role(scope, id)
    role
  end

  defp submit(view, attrs) do
    view |> form("#account-role-form", %{"role" => attrs}) |> render_submit()
  end

  describe "as an admin" do
    setup ctx, do: join(ctx, :admin)

    test "lists Owner locked with All, then Admin and Member with counts",
         %{conn: conn} = ctx do
      owner = role(ctx.account, "owner")
      admin = role(ctx.account, "admin")
      member = role(ctx.account, "member")

      {:ok, view, _html} = live(conn, roles_path(ctx.account))

      assert has_element?(view, "#account-roles-page")
      assert has_element?(view, "#role-locked-#{owner.id}")
      refute has_element?(view, "#edit-role-#{owner.id}")
      refute has_element?(view, "#delete-role-#{owner.id}")
      assert has_element?(view, "#roles-#{owner.id}", "All")
      assert has_element?(view, "#roles-#{admin.id}", "Admin")
      assert has_element?(view, "#roles-#{admin.id}", "Manages users and roles")
      assert has_element?(view, "#edit-role-#{admin.id}")
      assert has_element?(view, "#delete-role-#{member.id}")

      html = view |> element("#roles-#{admin.id}") |> render()
      assert html =~ ~r/>\s*1\s*</
    end

    test "the sidebar links to the page in both layouts", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, roles_path(ctx.account))
      href = roles_path(ctx.account)

      assert has_element?(view, ~s|#sidebar-account-roles[href="#{href}"]|)
      assert has_element?(view, ~s|#mobile-sidebar-account-roles[href="#{href}"]|)
    end

    test "the form groups permissions under Members, Roles and Fixture",
         %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, roles_path(ctx.account) <> "/new")

      assert has_element?(view, "#account-role-modal")
      assert has_element?(view, "#permissions-members", "Members")
      assert has_element?(view, "#permissions-members", "Add users to the account")
      assert has_element?(view, "#permissions-roles", "Roles")
      assert has_element?(view, "#permissions-fixture", "Fixture")
      assert has_element?(view, "#permissions-fixture", "Do restricted fixture things")
    end

    test "fixture:restricted is disabled because the admin does not hold it",
         %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, roles_path(ctx.account) <> "/new")

      assert has_element?(view, "input#permission-fixture-restricted[disabled]")
      refute has_element?(view, "input#permission-fixture-view[disabled]")
    end

    test "creates a role", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, roles_path(ctx.account))
      view |> element("#new-account-role") |> render_click()
      assert_patch(view, roles_path(ctx.account) <> "/new")

      html = submit(view, %{"name" => "Custom", "permissions" => ["fixture:view"]})

      assert html =~ "Role created."
      assert_patch(view, roles_path(ctx.account))

      [created] =
        Enum.filter(Authorization.list_roles(account_scope(ctx)), &(&1.name == "Custom"))

      assert Role.permission_names(created) == ["fixture:view"]
      assert has_element?(view, "#roles-#{created.id}", "Custom")
      refute has_element?(view, "#account-role-modal")
    end

    test "shows validation errors for a blank and a duplicate name", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, roles_path(ctx.account) <> "/new")

      assert submit(view, %{"name" => ""}) =~ "can&#39;t be blank"
      assert submit(view, %{"name" => "member"}) =~ "has already been taken"
      assert has_element?(view, "#account-role-modal")
    end

    test "edits Member, and the change is stored", %{conn: conn} = ctx do
      member = role(ctx.account, "member")
      {:ok, view, _html} = live(conn, roles_path(ctx.account))

      view |> element("#edit-role-#{member.id}") |> render_click()
      assert_patch(view, roles_path(ctx.account) <> "/#{member.id}/edit")

      html =
        submit(view, %{
          "name" => "Staff",
          "description" => "Everyone else",
          "permissions" => ["members:view", "fixture:view"]
        })

      assert html =~ "Role updated."
      updated = fresh(account_scope(ctx), member.id)
      assert updated.name == "Staff"
      assert updated.description == "Everyone else"
      assert Enum.sort(Role.permission_names(updated)) == ["fixture:view", "members:view"]
      assert updated.lock_version == member.lock_version + 1
    end

    test "unticking every permission saves an empty set", %{conn: conn} = ctx do
      member = role(ctx.account, "member")
      {:ok, view, _html} = live(conn, roles_path(ctx.account) <> "/#{member.id}/edit")

      html =
        render_hook(view, "save", %{
          "role" => %{"name" => "Member", "lock_version" => "#{member.lock_version}"}
        })

      assert html =~ "Role updated."
      assert Role.permission_names(fresh(account_scope(ctx), member.id)) == []
    end

    test "a forged save granting fixture:restricted is refused", %{conn: conn} = ctx do
      member = role(ctx.account, "member")
      {:ok, view, _html} = live(conn, roles_path(ctx.account) <> "/#{member.id}/edit")
      before = Role.permission_names(fresh(account_scope(ctx), member.id))

      html =
        render_hook(view, "save", %{
          "role" => %{
            "name" => "Member",
            "permissions" => ["fixture:restricted"],
            "lock_version" => "#{member.lock_version}"
          }
        })

      assert html =~ "You are not authorized to do that."
      assert Role.permission_names(fresh(account_scope(ctx), member.id)) == before
    end

    test "a stale form is refused", %{conn: conn} = ctx do
      member = role(ctx.account, "member")
      {:ok, view, _html} = live(conn, roles_path(ctx.account) <> "/#{member.id}/edit")

      {:ok, _} =
        Authorization.update_role(owner_scope(ctx.account), member.id, %{name: "Renamed"})

      html = submit(view, %{"name" => "Mine"})

      assert html =~ "This role changed while you were editing. Reopen it and try again."
      assert fresh(account_scope(ctx), member.id).name == "Renamed"
    end

    test "a malformed lock_version is refused as stale", %{conn: conn} = ctx do
      member = role(ctx.account, "member")
      {:ok, view, _html} = live(conn, roles_path(ctx.account) <> "/#{member.id}/edit")

      html =
        render_hook(view, "save", %{"role" => %{"name" => "X", "lock_version" => "abc"}})

      assert html =~ "This role changed while you were editing."
    end

    test "cannot delete a role that is assigned", %{conn: conn} = ctx do
      admin = role(ctx.account, "admin")
      {:ok, view, _html} = live(conn, roles_path(ctx.account))

      html = view |> element("#delete-role-#{admin.id}") |> render_click()

      assert html =~ "This role is still assigned to users."
      assert has_element?(view, "#roles-#{admin.id}")
    end

    test "deletes an unassigned role", %{conn: conn} = ctx do
      extra = role_fixture(ctx.account, %{name: "Temp"})
      {:ok, view, _html} = live(conn, roles_path(ctx.account))
      assert has_element?(view, "#roles-#{extra.id}")

      html = view |> element("#delete-role-#{extra.id}") |> render_click()

      assert html =~ "Role deleted."
      refute has_element?(view, "#roles-#{extra.id}")
      assert {:error, :not_found} = Authorization.get_role(account_scope(ctx), extra.id)
    end

    test "a forged edit or delete of Owner is refused", %{conn: conn} = ctx do
      owner = role(ctx.account, "owner")
      {:ok, view, _html} = live(conn, roles_path(ctx.account))

      assert render_hook(view, "delete", %{"id" => owner.id}) =~
               "The Owner role cannot be changed."

      assert render_hook(view, "save", %{"id" => owner.id, "role" => %{"name" => "Boss"}}) =~
               "The Owner role cannot be changed."

      assert fresh(account_scope(ctx), owner.id).name == "Owner"
    end

    test "opening the edit URL of Owner is refused", %{conn: conn} = ctx do
      owner = role(ctx.account, "owner")
      path = roles_path(ctx.account)

      assert {:error, {:live_redirect, %{to: ^path, flash: flash}}} =
               live(conn, path <> "/#{owner.id}/edit")

      assert flash["error"] == "The Owner role cannot be changed."
    end

    test "an edit URL for another account's role shows Role not found", %{conn: conn} = ctx do
      other = account_fixture(%{name: "Other"})
      foreign = role(other, "member")
      path = roles_path(ctx.account)

      for id <- [foreign.id, "not-a-uuid"] do
        assert {:error, {:live_redirect, %{to: ^path, flash: flash}}} =
                 live(conn, path <> "/#{id}/edit")

        assert flash["error"] == "Role not found."
      end
    end

    test "forged events with a missing, malformed or foreign id flash instead of crashing",
         %{conn: conn} = ctx do
      foreign = role(account_fixture(%{name: "Other"}), "member")
      {:ok, view, _html} = live(conn, roles_path(ctx.account))

      for params <- [%{}, %{"id" => "nope"}, %{"id" => foreign.id}, %{"id" => 5}] do
        assert render_hook(view, "delete", params) =~ "Role not found."
      end

      assert render_hook(view, "save", %{}) =~ "Role not found."
      assert render_hook(view, "save", %{"role" => "junk"}) =~ "Role not found."

      assert render_hook(view, "save", %{"id" => foreign.id, "role" => %{"name" => "x"}}) =~
               "Role not found."

      assert render_hook(view, "validate", %{}) =~ "Roles"
      assert render_hook(view, "whatever", %{}) =~ "Roles"
      assert Authorization.get_role(account_scope(ctx), foreign.id) == {:error, :not_found}
    end

    test "a role with a grant outside the catalog opens and saves, dropping the grant",
         %{conn: conn} = ctx do
      extra = role_fixture(ctx.account, %{name: "Legacy", permissions: ["members:view"]})
      Repo.insert!(%RolePermission{role_id: extra.id, permission: "legacy:thing"})
      {:ok, view, _html} = live(conn, roles_path(ctx.account) <> "/#{extra.id}/edit")

      refute has_element?(view, ~s|input[value="legacy:thing"]|)
      assert has_element?(view, "input#permission-members-view[checked]")

      assert submit(view, %{"name" => "Legacy", "permissions" => ["members:view"]}) =~
               "Role updated."

      assert Role.permission_names(fresh(account_scope(ctx), extra.id)) == ["members:view"]
    end

    test "removing roles:manage from their own only role sends them to the dashboard",
         %{conn: conn} = ctx do
      admin = role(ctx.account, "admin")
      {:ok, view, _html} = live(conn, roles_path(ctx.account))

      {:ok, _} =
        Authorization.update_role(owner_scope(ctx.account), admin.id, %{
          permissions: ["members:view"]
        })

      assert_redirect(view, "/dashboard/accounts/#{ctx.account.slug}")
    end

    test "losing roles:manage while the form is open sends them back to the list",
         %{conn: conn} = ctx do
      admin = role(ctx.account, "admin")
      {:ok, view, _html} = live(conn, roles_path(ctx.account) <> "/new")
      assert has_element?(view, "#account-role-modal")

      {:ok, _} =
        Authorization.update_role(owner_scope(ctx.account), admin.id, %{
          permissions: ["roles:view", "members:view"]
        })

      assert_patch(view, roles_path(ctx.account))
      refute has_element?(view, "#account-role-modal")
      refute has_element?(view, "#new-account-role")
    end
  end

  describe "as a view-only user" do
    setup ctx do
      %{account: account} = ctx = join(ctx, :member)
      viewer = role_fixture(account, %{name: "Viewer", permissions: ["roles:view"]})

      {:ok, _} =
        Authorization.set_member_roles(owner_scope(account), ctx.membership.id, [viewer.id])

      ctx
    end

    test "sees the list without controls and cannot open the form", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, roles_path(ctx.account))

      assert has_element?(view, "#account-roles")
      refute has_element?(view, "#new-account-role")
      refute has_element?(view, "[id^=edit-role-]")
      refute has_element?(view, "[id^=delete-role-]")

      member = role(ctx.account, "member")
      path = roles_path(ctx.account)

      for url <- [path <> "/new", path <> "/#{member.id}/edit"] do
        assert {:error, {:live_redirect, %{to: ^path, flash: flash}}} = live(conn, url)
        assert flash["error"] == "You are not authorized to do that."
      end
    end

    test "forged save and delete change nothing", %{conn: conn} = ctx do
      member = role(ctx.account, "member")
      {:ok, view, _html} = live(conn, roles_path(ctx.account))

      assert render_hook(view, "delete", %{"id" => member.id}) =~
               "You are not authorized to do that."

      assert render_hook(view, "save", %{"id" => member.id, "role" => %{"name" => "Hacked"}}) =~
               "You are not authorized to do that."

      assert fresh(account_scope(ctx), member.id).name == "Member"
    end
  end

  describe "as a member" do
    setup ctx, do: join(ctx, :member)

    test "is sent to the dashboard", %{conn: conn} = ctx do
      dashboard = "/dashboard/accounts/#{ctx.account.slug}"

      assert {:error, {:redirect, %{to: ^dashboard, flash: flash}}} =
               live(conn, roles_path(ctx.account))

      assert flash["error"] == "You are not authorized to view this page."
    end

    test "the sidebar has no Roles item", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/dashboard/accounts/#{ctx.account.slug}")

      refute has_element?(view, "#sidebar-account-roles")
      refute has_element?(view, "#mobile-sidebar-account-roles")
    end
  end

  describe "as an owner" do
    setup ctx, do: join(ctx, :owner)

    test "can tick every permission, including fixture:restricted", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, roles_path(ctx.account) <> "/new")

      refute has_element?(view, "input[id^=permission-][disabled]")

      all = for {_f, perms} <- Catalog.grouped(), p <- perms, do: p.name
      assert submit(view, %{"name" => "Everything", "permissions" => all}) =~ "Role created."

      [created] =
        Enum.filter(Authorization.list_roles(account_scope(ctx)), &(&1.name == "Everything"))

      assert Enum.sort(Role.permission_names(created)) == Enum.sort(all)
    end
  end

  test "the list updates when another session creates a role", %{conn: conn} = ctx do
    %{account: account} = join(ctx, :admin)
    {:ok, view, _html} = live(conn, roles_path(account))

    {:ok, created} =
      Authorization.create_role(owner_scope(account), %{name: "Fresh", permissions: []})

    assert render(view) =~ "Fresh"
    assert has_element?(view, "#roles-#{created.id}")
  end

  defp account_scope(%{user: user, account: account}), do: account_scope_fixture(user, account)
end
