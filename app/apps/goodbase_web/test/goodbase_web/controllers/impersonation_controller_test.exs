defmodule GoodBaseWeb.ImpersonationControllerTest do
  use GoodBaseWeb.ConnCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures, only: [assign_role: 2]
  import Phoenix.LiveViewTest

  alias GoodBase.Accounts
  alias GoodBase.Accounts.Impersonation
  alias GoodBase.{Authorization, Repo}

  setup do
    account = account_fixture()
    [admin, member] = [user_fixture(), user_fixture()]
    account_user_fixture(admin, account, :admin)
    member_au = account_user_fixture(member, account, :member)

    %{account: account, admin: admin, member: member, member_au: member_au}
  end

  defp token_id(conn), do: Accounts.session_token_id(get_session(conn, :user_token))
  defp users_path(account), do: ~p"/dashboard/accounts/#{account.slug}/users"
  defp home(account), do: ~p"/dashboard/accounts/#{account.slug}"

  defp start_account(conn, account, user_id),
    do: post(conn, ~p"/dashboard/accounts/#{account.slug}/impersonation", %{"user_id" => user_id})

  describe "starting an account impersonation" do
    test "acts as the member from then on", c do
      conn = log_in_user(build_conn(), c.admin)
      token_id = token_id(conn)

      conn = start_account(conn, c.account, c.member.id)

      assert redirected_to(conn) == home(c.account)

      assert Phoenix.Flash.get(conn.assigns.flash, :info) ==
               "You're now acting as #{c.member.email}."

      assert %{target_user_id: target_id} = Impersonation.open_for_token(token_id)
      assert target_id == c.member.id

      conn = get(recycle(conn), home(c.account))
      assert conn.assigns.current_scope.user.id == c.member.id
    end

    test "sends a stale login to log in again", c do
      two_hours_ago = NaiveDateTime.add(NaiveDateTime.utc_now(:second), -2, :hour)
      conn = log_in_user(build_conn(), c.admin, token_authenticated_at: two_hours_ago)

      conn = start_account(conn, c.account, c.member.id)

      assert redirected_to(conn) == ~p"/users/log-in"
      assert get_session(conn, :user_return_to) == users_path(c.account)
      assert Repo.aggregate(Impersonation, :count) == 0
    end

    test "refuses a member without the permission", c do
      other = user_fixture()
      account_user_fixture(other, c.account, :member)

      conn = build_conn() |> log_in_user(c.member) |> start_account(c.account, other.id)

      assert redirected_to(conn) == users_path(c.account)
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "You can't impersonate that user."
      assert Repo.aggregate(Impersonation, :count) == 0
    end

    test "refuses a second start and keeps the first", c do
      other = user_fixture()
      account_user_fixture(other, c.account, :member)
      conn = log_in_user(build_conn(), c.admin)
      conn = start_account(conn, c.account, c.member.id)

      conn = conn |> recycle() |> start_account(c.account, other.id)

      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "You can't impersonate that user."
      assert %{target_user_id: target_id} = Impersonation.open_for_token(token_id(conn))
      assert target_id == c.member.id
    end
  end

  describe "starting an installation impersonation" do
    test "a superadmin acts as the user everywhere", c do
      conn = log_in_user(build_conn(), superadmin_fixture())

      conn = post(conn, ~p"/admin/users/#{c.member.id}/impersonation")

      assert redirected_to(conn) == ~p"/dashboard"
      assert %{kind: :installation} = Impersonation.open_for_token(token_id(conn))
    end

    test "is a 404 for anyone else", c do
      conn = log_in_user(build_conn(), c.admin)

      assert_error_sent 404, fn -> post(conn, ~p"/admin/users/#{c.member.id}/impersonation") end
      assert Repo.aggregate(Impersonation, :count) == 0
    end
  end

  describe "stopping" do
    setup c do
      conn =
        c.admin |> then(&log_in_user(build_conn(), &1)) |> start_account(c.account, c.member.id)

      %{conn: recycle(conn), row: Impersonation.open_for_token(token_id(conn))}
    end

    test "returns to the account as the real user", c do
      conn = delete(c.conn, ~p"/impersonation")

      assert redirected_to(conn) == home(c.account)
      assert Phoenix.Flash.get(conn.assigns.flash, :info) == "You're acting as yourself again."
      assert %{end_reason: :stopped} = Repo.reload(c.row)
    end

    test "works after the target left the account", c do
      Repo.delete!(c.member_au)

      delete(c.conn, ~p"/impersonation")

      assert %{end_reason: :stopped} = Repo.reload(c.row)
    end

    test "another session of the same user can't stop it", c do
      build_conn() |> log_in_user(c.admin) |> delete(~p"/impersonation")

      assert Repo.reload(c.row).ended_at == nil
    end

    test "an installation impersonation returns to the admin users page" do
      operator = superadmin_fixture()

      conn =
        build_conn()
        |> log_in_user(operator)
        |> post(~p"/admin/users/#{user_fixture().id}/impersonation")

      conn = conn |> recycle() |> delete(~p"/impersonation")

      assert redirected_to(conn) == ~p"/admin/users"
    end
  end

  describe "while a superadmin impersonates" do
    setup c do
      conn =
        build_conn()
        |> log_in_user(superadmin_fixture())
        |> post(~p"/admin/users/#{c.admin.id}/impersonation")

      %{conn: recycle(conn)}
    end

    test "/admin is a 404", c do
      assert_error_sent 404, fn -> get(c.conn, ~p"/admin/debug-log") end
    end

    test "credential pages are refused", c do
      conn = get(c.conn, ~p"/users/settings")
      assert redirected_to(conn) == ~p"/dashboard"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Unavailable while impersonating."

      hashed = Repo.reload!(c.admin).hashed_password

      conn =
        post(c.conn, ~p"/users/update-password", %{
          "user" => %{
            "password" => "a new password 1234",
            "password_confirmation" => "a new password 1234"
          }
        })

      assert redirected_to(conn) == ~p"/dashboard"
      assert Repo.reload!(c.admin).hashed_password == hashed
    end

    @tag :mcp
    test "OAuth authorize page is refused", c do
      conn = get(c.conn, "/oauth/authorize?client_id=x")
      assert redirected_to(conn) == ~p"/dashboard"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Unavailable while impersonating."
    end

    test "creating a service account key is refused", c do
      :ok = assign_role(c.member_au, Authorization.template_role(c.account.id, "owner"))
      service = service_account_fixture(c.account)
      path = ~p"/dashboard/accounts/#{c.account.slug}/service-accounts"
      path = path <> "/#{service.id}/credentials/new"

      assert {:error, {:redirect, %{to: "/dashboard", flash: flash}}} = live(c.conn, path)
      assert flash["error"] == "Unavailable while impersonating."

      assert {:ok, _view, _html} = build_conn() |> log_in_user(c.member) |> live(path)
    end
  end
end
