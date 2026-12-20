defmodule GoodBaseWeb.UserAuthImpersonationTest do
  use GoodBaseWeb.ConnCase, async: true

  import Ecto.Query
  import GoodBase.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Impersonation, Scope}
  alias GoodBase.Repo
  alias GoodBaseWeb.UserAuth

  setup %{conn: conn} do
    operator = superadmin_fixture()
    target = user_fixture()

    conn =
      conn
      |> Map.replace!(:secret_key_base, GoodBaseWeb.Endpoint.config(:secret_key_base))
      |> log_in_user(operator)
      |> fetch_flash()

    token = get_session(conn, :user_token)

    {:ok, row} =
      Impersonation.start(Scope.for_user(operator), target.id,
        session_token_id: Accounts.session_token_id(token)
      )

    %{conn: conn, operator: operator, target: target, token: token, row: row}
  end

  defp fetch(conn), do: UserAuth.fetch_current_scope_for_user(conn, [])
  defp reload(row), do: Repo.get!(Impersonation, row.id)

  describe "an installation impersonation" do
    test "makes every request act as the target", c do
      conn = fetch(c.conn)

      assert conn.assigns.current_scope.user.id == c.target.id
      assert Scope.real_user(conn.assigns.current_scope).id == c.operator.id
      assert conn.assigns.current_scope.impersonator.impersonation_id == c.row.id
      refute Scope.superadmin?(conn.assigns.current_scope)
    end

    test "ends at expiry and the request acts as the real user", c do
      past = DateTime.add(DateTime.utc_now(), -1, :second)

      c.row
      |> Ecto.Changeset.change(started_at: DateTime.add(past, -60, :minute), expires_at: past)
      |> Repo.update!()

      conn = fetch(c.conn)

      assert conn.assigns.current_scope.user.id == c.operator.id
      assert conn.assigns.current_scope.impersonator == nil
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "expired"
      assert %{end_reason: :expired} = reload(c.row)
    end

    test "ends when the operator is no longer a superadmin", c do
      {:ok, _} = Accounts.set_superadmin(c.operator, false)

      conn = fetch(c.conn)

      assert conn.assigns.current_scope.user.id == c.operator.id
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "can no longer act"
      assert %{end_reason: :revoked} = reload(c.row)
    end

    test "a cookie copied before a stop acts as the real user after it", c do
      copied = c.conn
      {:ok, [_]} = Impersonation.stop(c.operator, Accounts.session_token_id(c.token), :stopped)

      conn = fetch(copied)

      assert conn.assigns.current_scope.user.id == c.operator.id
      assert conn.assigns.current_scope.impersonator == nil
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == nil
    end
  end

  test "an account impersonation isn't applied outside its account", %{conn: conn} do
    account = account_fixture()
    admin = user_fixture()
    member = user_fixture()
    account_user_fixture(admin, account, :admin)
    account_user_fixture(member, account, :member)

    conn = log_in_user(conn, admin)
    token_id = Accounts.session_token_id(get_session(conn, :user_token))

    {:ok, row} =
      Impersonation.start(
        GoodBase.AuthorizationFixtures.account_scope_fixture(admin, account),
        member.id,
        session_token_id: token_id
      )

    conn = fetch(conn)

    assert conn.assigns.current_scope.user.id == admin.id
    assert conn.assigns.current_scope.impersonator == nil
    assert conn.assigns.impersonation.id == row.id
  end

  describe "an account impersonation" do
    setup do
      [account_a, account_b] = [account_fixture(), account_fixture()]
      [admin, member] = [user_fixture(), user_fixture()]
      account_user_fixture(admin, account_a, :admin)
      account_user_fixture(admin, account_b, :admin)
      account_user_fixture(member, account_a, :member)

      conn = log_in_user(build_conn(), admin)
      token_id = Accounts.session_token_id(get_session(conn, :user_token))

      {:ok, row} =
        Impersonation.start(
          GoodBase.AuthorizationFixtures.account_scope_fixture(admin, account_a),
          member.id,
          session_token_id: token_id
        )

      %{
        conn: conn,
        account_a: account_a,
        account_b: account_b,
        admin: admin,
        member: member,
        row: row
      }
    end

    test "acts as the target with the target's permissions in its account", c do
      conn = get(c.conn, ~p"/dashboard/accounts/#{c.account_a.slug}")

      assert conn.assigns.current_scope.user.id == c.member.id
      assert conn.assigns.current_scope.impersonator.user.id == c.admin.id
      refute MapSet.member?(conn.assigns.current_scope.permissions, "roles:view")

      conn = get(c.conn, ~p"/dashboard/accounts/#{c.account_a.slug}/roles")
      assert redirected_to(conn) == ~p"/dashboard/accounts/#{c.account_a.slug}"
    end

    test "acts as the real user in another account and on account-less pages", c do
      conn = get(c.conn, ~p"/dashboard/accounts/#{c.account_b.slug}")
      assert conn.assigns.current_scope.user.id == c.admin.id
      assert conn.assigns.current_scope.impersonator == nil

      conn = get(c.conn, ~p"/users/settings")
      assert conn.assigns.current_scope.user.id == c.admin.id

      assert reload(c.row).ended_at == nil
    end

    test "ends when a role change revokes it on an open page", c do
      {:ok, view, _html} = live(c.conn, ~p"/dashboard/accounts/#{c.account_a.slug}/users")
      admin_role = GoodBase.Authorization.template_role(c.account_a.id, "admin")

      Repo.delete_all(
        from(rp in GoodBase.Authorization.RolePermission,
          where: rp.role_id == ^admin_role.id and rp.permission == "members:impersonate"
        )
      )

      Phoenix.PubSub.broadcast(
        GoodBase.PubSub,
        GoodBase.Authorization.permissions_topic(c.account_a.id),
        {:permissions_changed, c.account_a.id}
      )

      assert_redirect(view, ~p"/dashboard/accounts/#{c.account_a.slug}")
      assert %{end_reason: :revoked} = reload(c.row)
    end

    test "an open page handles no event after a stop elsewhere", c do
      home = ~p"/dashboard/accounts/#{c.account_a.slug}"
      {:ok, view, _html} = live(c.conn, home <> "/users")
      {:ok, [_]} = Impersonation.stop(c.admin, c.row.session_token_id, :stopped)

      assert {:error, {:redirect, %{to: ^home}}} = render_hook(view, "anything", %{})
    end

    test "an open page handles no message after a stop elsewhere", c do
      home = ~p"/dashboard/accounts/#{c.account_a.slug}"
      {:ok, view, _html} = live(c.conn, home <> "/users")
      {:ok, [_]} = Impersonation.stop(c.admin, c.row.session_token_id, :stopped)

      send(view.pid, {:some_broadcast, :payload})

      assert_redirect(view, home)
    end

    test "an open page leaves at expiry without an event", c do
      now = DateTime.utc_now()

      # Long enough that the page mounts before expiry under a loaded test run;
      # a page that mounts after it never impersonates, so it has nothing to leave.
      c.row
      |> Ecto.Changeset.change(
        started_at: now,
        expires_at: DateTime.add(now, 1_000, :millisecond)
      )
      |> Repo.update!()

      home = ~p"/dashboard/accounts/#{c.account_a.slug}"
      {:ok, view, _html} = live(c.conn, home <> "/users")

      assert_redirect(view, home, 3_000)
      assert %{end_reason: :expired} = reload(c.row)
    end
  end

  test "an installation impersonation's open page handles no event after a stop", c do
    account = account_fixture()
    account_user_fixture(c.target, account, :member)
    {:ok, view, _html} = live(c.conn, ~p"/dashboard/accounts/#{account.slug}/users")
    {:ok, [_]} = Impersonation.stop(c.operator, c.row.session_token_id, :stopped)

    assert {:error, {:redirect, %{to: "/dashboard"}}} = render_hook(view, "anything", %{})
  end

  test "an installation impersonation reaches the target's accounts without moving the operator's last account",
       c do
    account = account_fixture()
    account_user_fixture(c.target, account, :member)

    conn =
      c.conn
      |> put_session(:last_account_id, "operator-account")
      |> get(~p"/dashboard/accounts/#{account.slug}")

    assert conn.assigns.current_scope.user.id == c.target.id
    assert conn.assigns.current_scope.account.id == account.id
    assert get_session(conn, :last_account_id) == "operator-account"
  end

  describe "session changes" do
    test "logging out ends the impersonation", c do
      c.conn |> fetch() |> UserAuth.log_out_user()
      assert %{end_reason: :logged_out} = reload(c.row)
    end

    test "logging in again as the same user keeps it on the new token", c do
      conn =
        c.conn
        |> assign(:current_scope, Scope.for_user(c.operator))
        |> UserAuth.log_in_user(c.operator)

      new_token = get_session(conn, :user_token)
      assert new_token != c.token

      row = reload(c.row)
      assert row.ended_at == nil
      assert row.expires_at == c.row.expires_at
      assert row.session_token_id == Accounts.session_token_id(new_token)
    end

    test "logging in as another user ends it", c do
      c.conn
      |> assign(:current_scope, Scope.for_user(c.operator))
      |> UserAuth.log_in_user(user_fixture())

      assert %{end_reason: :logged_out} = reload(c.row)
    end

    test "the periodic token reissue keeps it on the new token", c do
      offset_user_token(c.token, -8, :day)

      conn = fetch(c.conn)

      new_token = get_session(conn, :user_token)
      assert new_token != c.token
      assert conn.assigns.current_scope.user.id == c.target.id
      assert reload(c.row).session_token_id == Accounts.session_token_id(new_token)
    end

    test "changing the password ends it", c do
      {:ok, _} = Accounts.update_user_password(c.operator, %{password: "a new password 1234"})
      assert %{end_reason: :logged_out} = reload(c.row)
    end
  end
end
