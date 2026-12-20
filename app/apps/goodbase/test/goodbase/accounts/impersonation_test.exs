defmodule GoodBase.Accounts.ImpersonationTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures

  alias GoodBase.Accounts
  alias GoodBase.Accounts.{Impersonation, Scope, UserToken}

  defp session_token_id(user) do
    token = Accounts.generate_user_session_token(user)
    Repo.get_by!(UserToken, token: token, context: "session").id
  end

  defp attrs(impersonator, target, token_id, overrides \\ %{}) do
    now = DateTime.utc_now()

    Map.merge(
      %{
        kind: :installation,
        impersonator_user_id: impersonator.id,
        target_user_id: target.id,
        session_token_id: token_id,
        started_at: now,
        expires_at: DateTime.add(now, 60, :minute)
      },
      overrides
    )
  end

  defp insert(attrs), do: %Impersonation{} |> Impersonation.changeset(attrs) |> Repo.insert()

  describe "the table" do
    setup do
      impersonator = superadmin_fixture()

      %{
        impersonator: impersonator,
        target: user_fixture(),
        token_id: session_token_id(impersonator)
      }
    end

    test "allows one open row per session token", %{
      impersonator: i,
      target: t,
      token_id: token_id
    } do
      assert {:ok, first} = insert(attrs(i, t, token_id))
      assert {:error, changeset} = insert(attrs(i, user_fixture(), token_id))
      assert %{session_token_id: [_]} = errors_on(changeset)

      first
      |> Ecto.Changeset.change(ended_at: DateTime.utc_now(), end_reason: :stopped)
      |> Repo.update!()

      assert {:ok, _second} = insert(attrs(i, user_fixture(), token_id))
    end

    test "refuses rows that break the rules", %{impersonator: i, target: t, token_id: token_id} do
      account = account_fixture()

      for bad <- [
            %{target_user_id: i.id},
            %{kind: :account},
            %{account_id: account.id},
            %{expires_at: DateTime.add(DateTime.utc_now(), -1, :minute)},
            %{end_reason: :stopped}
          ] do
        assert {:error, %Ecto.Changeset{}} = insert(attrs(i, t, token_id, bad)), inspect(bad)
      end

      assert Repo.aggregate(Impersonation, :count) == 0
    end

    test "keeps the row when its session token is deleted",
         %{impersonator: i, target: t, token_id: token_id} do
      {:ok, row} = insert(attrs(i, t, token_id))
      Repo.delete_all(from ut in UserToken, where: ut.id == ^token_id)

      assert %Impersonation{session_token_id: nil} = Repo.get!(Impersonation, row.id)
    end
  end

  describe "lifecycle" do
    setup do
      account = account_fixture()
      admin = user_fixture()
      member = user_fixture()
      admin_au = account_user_fixture(admin, account, :admin)
      member_au = account_user_fixture(member, account, :member)
      token = Accounts.generate_user_session_token(admin)

      %{
        account: account,
        admin: admin,
        admin_au: admin_au,
        member: member,
        member_au: member_au,
        token: token,
        token_id: Accounts.session_token_id(token),
        scope: GoodBase.AuthorizationFixtures.account_scope_fixture(admin, account)
      }
    end

    defp start(c, target \\ nil),
      do: Impersonation.start(c.scope, (target || c.member).id, session_token_id: c.token_id)

    defp reload(row), do: Repo.get!(Impersonation, row.id)

    test "locking a target ends the impersonation even after unlock", c do
      owner = user_fixture()
      account_user_fixture(owner, c.account, :owner)
      scope = GoodBase.AuthorizationFixtures.account_scope_fixture(owner, c.account)
      assert {:ok, row} = start(c)

      assert {:ok, _} = Accounts.lock_account_member(scope, c.member_au.id)
      assert Impersonation.open_for_token(c.token_id) == nil
      assert {:error, :not_found} = start(c)

      assert {:ok, _} = Accounts.unlock_account_member(scope, c.member_au.id)
      assert {:error, :ended} = Impersonation.check(reload(row), c.admin)
    end

    test "locking an impersonator ends their open impersonation even after unlock", c do
      owner = user_fixture()
      account_user_fixture(owner, c.account, :owner)
      scope = GoodBase.AuthorizationFixtures.account_scope_fixture(owner, c.account)
      assert {:ok, row} = start(c)

      assert {:ok, _} = Accounts.lock_account_member(scope, c.admin_au.id)
      assert Impersonation.open_for_token(c.token_id) == nil
      assert {:error, :forbidden} = start(c)

      assert {:ok, _} = Accounts.unlock_account_member(scope, c.admin_au.id)
      assert {:error, :ended} = Impersonation.check(reload(row), c.admin)
    end

    test "start/3 opens a row the session finds by its token", c do
      assert {:ok, row} = start(c)

      assert %Impersonation{
               kind: :account,
               account_id: account_id,
               impersonator_account_user_id: admin_au_id,
               target_account_user_id: member_au_id
             } = row

      assert {account_id, admin_au_id, member_au_id} ==
               {c.account.id, c.admin_au.id, c.member_au.id}

      assert DateTime.diff(row.expires_at, row.started_at, :minute) == 60
      assert Impersonation.open_for_token(c.token_id).id == row.id
      assert Impersonation.open_for_token(nil) == nil
    end

    test "start/3 refuses a second impersonation of the session", c do
      {:ok, row} = start(c)
      other = user_fixture()
      account_user_fixture(other, c.account, :member)

      assert {:error, :impersonating} = start(c, other)
      assert reload(row).ended_at == nil
    end

    test "start/3 needs a login within ten minutes", c do
      override_token_authenticated_at(
        c.token,
        NaiveDateTime.add(NaiveDateTime.utc_now(:second), -11, :minute)
      )

      assert {:error, :stale_login} = start(c)
      assert Repo.aggregate(Impersonation, :count) == 0
    end

    test "start/3 refuses another user's session token", c do
      other_token_id = Accounts.session_token_id(Accounts.generate_user_session_token(c.member))

      assert {:error, :forbidden} =
               Impersonation.start(c.scope, c.member.id, session_token_id: other_token_id)
    end

    test "start/3 passes on the rule's refusals", c do
      assert {:error, :not_found} = start(c, user_fixture())
      assert Repo.aggregate(Impersonation, :count) == 0
    end

    test "start/3 replaces an expired open row", c do
      {:ok, old} = start(c)
      expire(old)

      assert {:ok, new} = start(c)
      assert %{ended_at: %DateTime{}, end_reason: :expired} = reload(old)
      assert Impersonation.open_for_token(c.token_id).id == new.id
    end

    test "check/2 returns the impersonator and the target", c do
      {:ok, row} = start(c)

      assert {:ok, impersonator, target} = Impersonation.check(row, c.admin)
      assert %{kind: :account, impersonation_id: id, expires_at: expires_at} = impersonator
      assert {id, expires_at} == {row.id, row.expires_at}
      assert impersonator.user.id == c.admin.id
      assert impersonator.account_user.id == c.admin_au.id
      assert target.user.id == c.member.id
      assert target.account_user.id == c.member_au.id
    end

    test "check/2 ends an expired row", c do
      {:ok, row} = start(c)
      row = expire(row)

      assert {:error, :expired} = Impersonation.check(row, c.admin)
      assert %{end_reason: :expired} = reload(row)
    end

    test "check/2 ends the row when the impersonator loses the permission", c do
      {:ok, row} = start(c)
      admin_role = GoodBase.Authorization.template_role(c.account.id, "admin")

      Repo.delete_all(
        from rp in GoodBase.Authorization.RolePermission,
          where: rp.role_id == ^admin_role.id and rp.permission == "members:impersonate"
      )

      assert {:error, :revoked} = Impersonation.check(row, c.admin)
      assert %{end_reason: :revoked} = reload(row)
    end

    test "check/2 ends the row when the target leaves the account", c do
      {:ok, row} = start(c)
      Repo.delete!(c.member_au)

      assert {:error, :revoked} = Impersonation.check(reload(row), c.admin)
      assert %{end_reason: :revoked} = reload(row)
    end

    test "check/2 ends an installation row when the superadmin flag is cleared" do
      operator = superadmin_fixture()
      target = user_fixture()
      token_id = Accounts.session_token_id(Accounts.generate_user_session_token(operator))

      {:ok, row} =
        Impersonation.start(Scope.for_user(operator), target.id, session_token_id: token_id)

      assert %{kind: :installation, account_id: nil} = row

      assert {:ok, %{kind: :installation, account_user: nil}, %{user: %{id: target_id}}} =
               Impersonation.check(row, operator)

      assert target_id == target.id

      {:ok, operator} = Accounts.set_superadmin(operator, false)
      assert {:error, :revoked} = Impersonation.check(row, operator)
    end

    test "check/2 reports a row ended elsewhere", c do
      {:ok, row} = start(c)
      Impersonation.stop(c.admin, c.token_id, :stopped)

      assert {:error, :ended} = Impersonation.check(reload(row), c.admin)
    end

    test "stop/3 ends only the user's own row, once", c do
      {:ok, row} = start(c)

      assert {:ok, []} = Impersonation.stop(c.member, c.token_id, :stopped)
      assert reload(row).ended_at == nil

      assert {:ok, [%{id: id}]} = Impersonation.stop(c.admin, c.token_id, :stopped)
      assert id == row.id
      ended_at = reload(row).ended_at

      assert {:ok, []} = Impersonation.stop(c.admin, c.token_id, :stopped)
      assert reload(row).ended_at == ended_at
    end

    test "end_for_tokens/2 ends the tokens' open rows", c do
      {:ok, row} = start(c)
      :ok = Impersonation.end_for_tokens([c.token_id], :logged_out)
      assert %{end_reason: :logged_out} = reload(row)
    end

    test "rebind/2 moves the open row to a new token and keeps its expiry", c do
      {:ok, row} = start(c)
      new_id = Accounts.session_token_id(Accounts.generate_user_session_token(c.admin))

      :ok = Impersonation.rebind(c.token_id, new_id)

      assert Impersonation.open_for_token(c.token_id) == nil
      assert %{id: id, expires_at: expires_at} = Impersonation.open_for_token(new_id)
      assert {id, expires_at} == {row.id, row.expires_at}
    end

    test "start and stop emit telemetry", c do
      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:goodbase, :impersonation, :start],
          [:goodbase, :impersonation, :stop]
        ])

      # The handler is global, so other async tests' impersonations arrive
      # here too. Match only this one's.
      {:ok, row} = start(c)
      id = row.id

      assert_received {[:goodbase, :impersonation, :start], ^ref, _,
                       %{impersonation_id: ^id} = start_meta}

      assert start_meta.kind == :account
      assert start_meta.account_id == c.account.id
      assert start_meta.impersonator_user_id == c.admin.id
      assert start_meta.target_user_id == c.member.id

      Impersonation.stop(c.admin, c.token_id, :stopped)
      Impersonation.stop(c.admin, c.token_id, :stopped)

      assert_received {[:goodbase, :impersonation, :stop], ^ref, _,
                       %{impersonation_id: ^id, reason: :stopped}}

      refute_received {[:goodbase, :impersonation, :stop], ^ref, _, %{impersonation_id: ^id}}
    end
  end

  defp expire(row) do
    past = DateTime.add(DateTime.utc_now(), -1, :second)

    row
    |> Ecto.Changeset.change(started_at: DateTime.add(past, -60, :minute), expires_at: past)
    |> Repo.update!()
  end
end
