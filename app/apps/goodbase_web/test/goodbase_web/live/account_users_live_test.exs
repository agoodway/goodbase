defmodule GoodBaseWeb.AccountUsersLiveTest do
  use GoodBaseWeb.ConnCase, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Impersonation, Scope}
  alias GoodBase.Authorization

  setup :register_and_log_in_user

  defp join(%{user: user}, role) do
    account = account_fixture(%{name: "Acme Corp"})
    %{account: account, membership: account_user_fixture(user, account, role)}
  end

  defp member_of(account, role) do
    user = user_fixture()
    %{user: user, membership: account_user_fixture(user, account, role)}
  end

  defp users_path(account), do: "/dashboard/accounts/#{account.slug}/users"
  defp role(account, key), do: Authorization.template_role(account.id, key)
  defp owner_scope(account), do: account_scope_fixture(member_of(account, :owner).user, account)

  defp invite(view, email, role_ids) do
    view
    |> form("#account-user-form", %{"email" => email, "role_ids" => role_ids})
    |> render_submit()
  end

  describe "as a member" do
    setup ctx, do: join(ctx, :member)

    test "lists users with role badges and no controls", %{conn: conn} = ctx do
      other = member_of(ctx.account, :owner)

      {:ok, view, _html} = live(conn, users_path(ctx.account))

      assert has_element?(view, "#account-users", ctx.user.email)
      assert has_element?(view, "#account-users", other.user.email)
      assert has_element?(view, "#account-users", "Owner")
      assert has_element?(view, "#account-users-count", "2 users")
      refute has_element?(view, "#add-account-user")
      refute has_element?(view, "[id^=member-actions-]")
      refute has_element?(view, "[id^=edit-roles-]")
      refute has_element?(view, "[id^=remove-]")
    end

    test "cannot open the add form or the roles form by URL", %{conn: conn} = ctx do
      for path <- [
            users_path(ctx.account) <> "/new",
            users_path(ctx.account) <> "/#{ctx.membership.id}/roles"
          ] do
        assert {:error, {:live_redirect, %{to: to, flash: flash}}} = live(conn, path)
        assert to == users_path(ctx.account)
        assert flash["error"] == "You are not authorized to do that."
      end
    end

    test "forged member-management events change nothing", %{conn: conn} = ctx do
      other = member_of(ctx.account, :member)
      admin_role = role(ctx.account, "admin")
      {:ok, view, _html} = live(conn, users_path(ctx.account))

      assert render_hook(view, "delete", %{"id" => other.membership.id}) =~
               "You are not authorized to do that."

      assert render_hook(view, "lock_access", %{"id" => other.membership.id}) =~
               "You are not authorized to do that."

      assert {:ok, %{locked_at: nil}} =
               Accounts.get_account_member(ctx.account.id, other.membership.id)

      assert render_hook(view, "save_roles", %{
               "member_id" => ctx.membership.id,
               "role_ids" => [admin_role.id]
             }) =~ "You are not authorized to do that."

      assert length(Accounts.list_account_members(ctx.account.id)) == 2

      [member] =
        Enum.filter(Accounts.list_account_members(ctx.account.id), &(&1.id == ctx.membership.id))

      assert [%{template_key: "member"}] = member.roles
    end

    test "the sidebar links to the page", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/dashboard/accounts/#{ctx.account.slug}")

      assert has_element?(view, ~s|#sidebar-account-users[href="#{users_path(ctx.account)}"]|)
    end
  end

  describe "as a user with no roles" do
    setup ctx do
      account = account_fixture(%{name: "Acme Corp"})
      {:ok, _} = Accounts.create_account_user(%{user_id: ctx.user.id, account_id: account.id})
      %{account: account}
    end

    test "is sent to the dashboard with the unauthorized flash, and the dashboard renders",
         %{conn: conn} = ctx do
      dashboard = "/dashboard/accounts/#{ctx.account.slug}"

      assert {:error, {:redirect, %{to: ^dashboard, flash: flash}}} =
               live(conn, users_path(ctx.account))

      assert flash["error"] == "You are not authorized to view this page."

      {:ok, view, _html} = live(conn, dashboard)
      assert has_element?(view, "#dashboard")
    end

    test "the sidebar has no Users item", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/dashboard/accounts/#{ctx.account.slug}")

      refute has_element?(view, "#sidebar-account-users")
    end
  end

  test "losing members:view while the page is open redirects to the dashboard",
       %{conn: conn} = ctx do
    %{account: account} = join(ctx, :member)
    scope = owner_scope(account)
    {:ok, view, _html} = live(conn, users_path(account))

    member_role = role(account, "member")
    {:ok, _} = Authorization.update_role(scope, member_role.id, %{permissions: []})

    assert_redirect(view, "/dashboard/accounts/#{account.slug}")
  end

  defmodule SeatLimit do
    use GoodBase.Accounts.Lifecycle
    def before_invite_member(_, _, _), do: {:error, :seat_limit}
  end

  describe "as an admin" do
    setup ctx, do: join(ctx, :admin)

    test "a downstream veto leaves the invite form usable", %{conn: conn, account: account} do
      GoodBase.TestEnv.put_env_on_exit(:goodbase, :extra_lifecycle_hooks, seats: SeatLimit)
      {:ok, view, _} = live(conn, users_path(account))
      view |> element("#add-account-user") |> render_click()
      email = unique_user_email()
      view |> form("#account-user-form", %{"email" => email}) |> render_submit()
      assert has_element?(view, "#account-user-form-error", "could not be completed")
      refute Accounts.get_user_by_email(email)
    end

    test "adds a user with Member ticked by default", %{conn: conn} = ctx do
      invited = user_fixture()
      member_role = role(ctx.account, "member")
      {:ok, view, _html} = live(conn, users_path(ctx.account))

      view |> element("#add-account-user") |> render_click()
      assert_patch(view, users_path(ctx.account) <> "/new")
      assert has_element?(view, "#account-user-modal #account-user-form")
      assert has_element?(view, "#account-user-form input#role-#{member_role.id}[checked]")

      event = [:goodbase, :operation, :stop]
      ref = :telemetry_test.attach_event_handlers(self(), [event])
      on_exit(fn -> :telemetry.detach(ref) end)
      view |> form("#account-user-form", %{"email" => invited.email}) |> render_submit()

      assert_received {^event, ^ref, _, %{name: "members.invite", outcome: :success} = metadata}
      assert metadata.correlation_id =~ ~r/\A[A-Za-z0-9_-]{16}\z/
      refute_received {^event, ^ref, _, _}
      refute inspect(metadata) =~ invited.email
      refute inspect(metadata) =~ member_role.id
      assert_patch(view, users_path(ctx.account))
      assert has_element?(view, "#account-users", invited.email)
      assert render(view) =~ "User added to account."
      refute has_element?(view, "#account-user-modal")

      added =
        Enum.find(Accounts.list_account_members(ctx.account.id), &(&1.user_id == invited.id))

      assert [%{template_key: "member"}] = added.roles

      subject = "You've been added to Acme Corp"
      assert_received {:email, %{subject: ^subject} = email}
      assert email.to == [{"", invited.email}]
      assert email.text_body =~ "/dashboard/accounts/#{ctx.account.slug}"
    end

    test "registers an unknown email and adds it", %{conn: conn} = ctx do
      email = unique_user_email()
      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "/new")

      invite(view, email, [role(ctx.account, "admin").id])

      assert has_element?(view, "#account-users", email)
      assert %{confirmed_at: nil} = Accounts.get_user_by_email(email)
    end

    test "sees Owner disabled in the checklist and cannot forge it", %{conn: conn} = ctx do
      invited = user_fixture()
      owner_role = role(ctx.account, "owner")
      admin_role = role(ctx.account, "admin")
      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "/new")

      assert has_element?(view, "#account-user-form input#role-#{owner_role.id}[disabled]")
      refute has_element?(view, "#account-user-form input#role-#{admin_role.id}[disabled]")

      html =
        view
        |> element("#account-user-form")
        |> render_submit(%{"email" => invited.email, "role_ids" => [owner_role.id]})

      assert html =~ "You are not authorized to do that."
      assert length(Accounts.list_account_members(ctx.account.id)) == 1
    end

    test "a role id of another account shows Role not found.", %{conn: conn} = ctx do
      invited = user_fixture()
      foreign = role(account_fixture(), "member")
      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "/new")

      html =
        view
        |> element("#account-user-form")
        |> render_submit(%{"email" => invited.email, "role_ids" => [foreign.id]})

      assert html =~ "Role not found."
      refute html =~ "User not found."
      assert length(Accounts.list_account_members(ctx.account.id)) == 1
    end

    test "shows an error for someone who is already a member", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "/new")

      assert invite(view, ctx.user.email, []) =~ "This user is already a member of the account"
    end

    test "shows an error for an invalid email", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "/new")

      assert invite(view, "not an email", []) =~ "must have the @ sign and no spaces"
      assert length(Accounts.list_account_members(ctx.account.id)) == 1
    end

    test "edits a member's roles", %{conn: conn} = ctx do
      other = member_of(ctx.account, :member)
      custom = role_fixture(ctx.account, %{name: "Custom", permissions: ["members:view"]})
      admin_role = role(ctx.account, "admin")
      {:ok, view, _html} = live(conn, users_path(ctx.account))

      view |> element("#edit-roles-#{other.membership.id}") |> render_click()
      assert_patch(view, users_path(ctx.account) <> "/#{other.membership.id}/roles")
      assert has_element?(view, "#account-user-roles-modal #account-user-roles-form")

      view
      |> form("#account-user-roles-form", %{"role_ids" => [admin_role.id, custom.id]})
      |> render_submit()

      assert_patch(view, users_path(ctx.account))
      assert has_element?(view, ~s|[id^="member-role-"][id$="-#{custom.id}"]|)
      assert render(view) =~ "Roles updated."
    end

    test "has no Edit roles or Remove control on an owner's row", %{conn: conn} = ctx do
      owner = member_of(ctx.account, :owner)
      {:ok, view, _html} = live(conn, users_path(ctx.account))

      refute has_element?(view, "#edit-roles-#{owner.membership.id}")
      refute has_element?(view, "#remove-#{owner.membership.id}")
      refute has_element?(view, "#remove-#{ctx.membership.id}")
    end

    test "sees a disabled Remove on their own row that says why", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, users_path(ctx.account))
      own = "#remove-self-#{ctx.membership.id}"

      assert has_element?(view, ~s|#{own}[aria-disabled="true"]|)
      assert has_element?(view, ~s|#{own}[aria-describedby="remove-self-reason"]|)
      refute has_element?(view, "#{own}[phx-click]")
      assert has_element?(view, "#remove-self-reason", "You can't remove yourself")
    end

    test "cannot save roles on an owner by a forged event", %{conn: conn} = ctx do
      owner = member_of(ctx.account, :owner)
      {:ok, view, _html} = live(conn, users_path(ctx.account))

      assert render_hook(view, "save_roles", %{
               "member_id" => owner.membership.id,
               "role_ids" => []
             }) =~
               "You are not authorized to do that."
    end

    test "removes a member", %{conn: conn} = ctx do
      other = member_of(ctx.account, :member)
      {:ok, view, _html} = live(conn, users_path(ctx.account))

      view |> element("#remove-#{other.membership.id}") |> render_click()
      event = [:goodbase, :operation, :stop]
      ref = :telemetry_test.attach_event_handlers(self(), [event])
      on_exit(fn -> :telemetry.detach(ref) end)
      html = view |> element("#confirm-remove-user-confirm") |> render_click()

      assert_received {^event, ^ref, _,
                       %{name: "members.remove", outcome: :success, revision: 1} = metadata}

      assert metadata.correlation_id =~ ~r/\A[A-Za-z0-9_-]{16}\z/
      refute_received {^event, ^ref, _, _}
      refute inspect(metadata) =~ other.membership.id
      refute inspect(metadata) =~ other.user.id
      refute inspect(metadata) =~ other.user.email
      assert html =~ "User removed from account."
      refute has_element?(view, "#account-users", other.user.email)
      assert has_element?(view, "#account-users-count", "1 user")
    end

    test "forged deletes report the reason", %{conn: conn} = ctx do
      owner = member_of(ctx.account, :owner)
      {:ok, view, _html} = live(conn, users_path(ctx.account))

      assert render_hook(view, "delete", %{"id" => ctx.membership.id}) =~
               "You cannot remove yourself."

      assert render_hook(view, "delete", %{"id" => owner.membership.id}) =~
               "You are not authorized to do that."

      assert render_hook(view, "delete", %{"id" => Ecto.UUID.generate()}) =~ "User not found."
      outsider = member_of(account_fixture(), :member)
      assert render_hook(view, "delete", %{"id" => outsider.membership.id}) =~ "User not found."
      assert length(Accounts.list_account_members(ctx.account.id)) == 2
    end

    test "forged events without an id flash User not found.", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, users_path(ctx.account))

      assert render_hook(view, "delete", %{}) =~ "User not found."
      assert render_hook(view, "save_roles", %{"role_ids" => []}) =~ "User not found."
      assert render_hook(view, "save_roles", %{"member_id" => 5}) =~ "User not found."
      assert render_hook(view, "unknown", %{}) =~ "Users"
      assert length(Accounts.list_account_members(ctx.account.id)) == 1
    end
  end

  describe "as an owner" do
    setup ctx, do: join(ctx, :owner)

    test "locks one account without signing the member out of another", %{conn: conn} = ctx do
      target = member_of(ctx.account, :member)
      other = account_fixture()
      account_user_fixture(target.user, other, :member)
      member_conn = log_in_user(build_conn(), target.user)
      dashboard = "/dashboard/accounts/#{ctx.account.slug}"
      {:ok, account_view, _} = live(member_conn, dashboard)
      {:ok, other_view, _} = live(member_conn, "/dashboard/accounts/#{other.slug}")
      {:ok, owner_view, _} = live(conn, users_path(ctx.account))
      id = target.membership.id

      assert has_element?(owner_view, "#member-actions-#{id}-trigger")
      owner_view |> element("#member-access-#{id}") |> render_click()
      assert has_element?(owner_view, "#confirm-lock-access")
      owner_view |> element("#confirm-lock-access-confirm") |> render_click()

      assert has_element?(owner_view, "#member-locked-#{id}", "Locked")
      refute has_element?(owner_view, "#impersonate-#{id}")
      assert_redirect(account_view, "/dashboard")
      assert has_element?(other_view, "#dashboard")
      assert {:error, {:redirect, %{to: "/dashboard"}}} = live(member_conn, dashboard)

      owner_view |> element("#member-access-#{id}", "Unlock access") |> render_click()
      refute has_element?(owner_view, "#member-locked-#{id}")
      assert {:ok, _, _} = live(member_conn, dashboard)

      assert {:ok, %{roles: [%{template_key: "member"}]}} =
               Accounts.get_account_member(ctx.account.id, id)
    end

    test "makes another owner", %{conn: conn} = ctx do
      other = member_of(ctx.account, :member)
      owner_role = role(ctx.account, "owner")
      member_role = role(ctx.account, "member")
      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "/#{other.membership.id}/roles")

      view
      |> form("#account-user-roles-form", %{"role_ids" => [owner_role.id, member_role.id]})
      |> render_submit()

      assert has_element?(view, "#edit-roles-#{other.membership.id}")
      assert {:ok, %{owner?: true}} = Authorization.resolve(other.user, ctx.account)
    end

    test "the only owner cannot untick Owner on themselves", %{conn: conn} = ctx do
      member_role = role(ctx.account, "member")
      {:ok, view, _html} = live(conn, users_path(ctx.account) <> "/#{ctx.membership.id}/roles")

      view
      |> form("#account-user-roles-form", %{"role_ids" => [member_role.id]})
      |> render_submit()

      assert render(view) =~ "An account must keep at least one owner."
      assert {:ok, %{owner?: true}} = Authorization.resolve(ctx.user, ctx.account)
    end
  end

  test "the list updates when another session changes a member's roles", %{conn: conn} = ctx do
    %{account: account} = join(ctx, :admin)
    other = member_of(account, :member)
    custom = role_fixture(account, %{name: "Custom"})
    scope = owner_scope(account)
    {:ok, view, _html} = live(conn, users_path(account))
    refute has_element?(view, ~s|[id^="member-role-"][id$="-#{custom.id}"]|)

    {:ok, _} =
      Authorization.set_member_roles(scope, other.membership.id, [
        role(account, "member").id,
        custom.id
      ])

    assert render(view) =~ "Custom"
    assert has_element?(view, ~s|[id^="member-role-"][id$="-#{custom.id}"]|)
  end

  test "a user outside the account is sent away", %{conn: conn} do
    account = account_fixture()

    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, users_path(account))
  end

  describe "impersonating" do
    test "an admin may impersonate members they cover, not themselves or an owner",
         %{conn: conn} = ctx do
      %{account: account, membership: mine} = join(ctx, :admin)
      member = member_of(account, :member)
      owner = member_of(account, :owner)

      {:ok, view, _html} = live(conn, users_path(account))

      assert has_element?(
               view,
               ~s|#impersonate-#{member.membership.id}[aria-label="Impersonate #{member.user.email}"]|
             )

      refute has_element?(view, "#impersonate-#{mine.id}")
      refute has_element?(view, "#impersonate-#{owner.membership.id}")
    end

    test "a member sees no Impersonate action", %{conn: conn} = ctx do
      %{account: account} = join(ctx, :member)
      other = member_of(account, :member)

      {:ok, view, _html} = live(conn, users_path(account))

      refute has_element?(view, "#impersonate-#{other.membership.id}")
    end

    test "confirming posts the start to the controller", %{conn: conn} = ctx do
      %{account: account} = join(ctx, :admin)
      member = member_of(account, :member)
      {:ok, view, _html} = live(conn, users_path(account))

      view |> element("#impersonate-#{member.membership.id}") |> render_click()
      assert has_element?(view, "#confirm-impersonate-user", member.user.email)

      view |> element("#confirm-impersonate-user-confirm") |> render_click()
      form = form(view, "#impersonate-form")

      assert render(form) =~ ~s|value="#{member.user.id}"|
      conn = follow_trigger_action(form, conn)

      assert redirected_to(conn) == "/dashboard/accounts/#{account.slug}"
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ member.user.email
    end

    test "hides lock controls and refuses lock events while impersonating an owner" do
      operator = superadmin_fixture()
      account = account_fixture()
      owner = member_of(account, :owner)
      member = member_of(account, :member)

      conn = log_in_user(build_conn(), operator)
      token = get_session(conn, :user_token)

      {:ok, _row} =
        Impersonation.start(
          Scope.for_user(operator),
          owner.user.id,
          session_token_id: Accounts.session_token_id(token)
        )

      {:ok, view, _html} = live(conn, users_path(account))

      refute has_element?(view, "#member-access-#{member.membership.id}")

      assert render_hook(view, "lock_access", %{"id" => member.membership.id}) =~
               "You are not authorized to do that."

      assert {:ok, %{locked_at: nil}} =
               Accounts.get_account_member(account.id, member.membership.id)
    end
  end
end
