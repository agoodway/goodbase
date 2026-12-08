defmodule GoodBase.AuthorizationLockingTest do
  # Two real connections, so the sandbox is switched to :auto. Not async: the
  # mode is global. Every row created here is deleted in on_exit.
  use ExUnit.Case, async: false

  import Ecto.Query
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.{Account, User}
  alias GoodBase.Authorization
  alias GoodBase.Authorization.AccountUserRole
  alias GoodBase.Repo

  setup do
    Sandbox.mode(Repo, :auto)

    on_exit(fn -> Sandbox.mode(Repo, :manual) end)

    :ok
  end

  test "a change waits for the account lock, then sees the committed owner change" do
    account = account_fixture()
    user_a = user_fixture()
    user_b = user_fixture()

    # Registered after the setup's on_exit, so it runs first, while the mode is :auto.
    on_exit(fn ->
      Repo.delete_all(from a in Account, where: a.id == ^account.id)
      Repo.delete_all(from u in User, where: u.id in ^[user_a.id, user_b.id])
    end)

    au_a = account_user_fixture(user_a, account, :owner)
    au_b = account_user_fixture(user_b, account, :owner)
    owner_role = Authorization.template_role(account.id, "owner")

    scope_a = account_scope_fixture(user_a, account)
    scope_b = account_scope_fixture(user_b, account)
    test_pid = self()

    # Process 1 (owner A) takes the account lock, removes Owner from B, and
    # stays inside its transaction until released.
    p1 =
      Task.async(fn ->
        Authorization.change_permissions(scope_a, "members:assign_roles", fn _resolved ->
          Repo.delete_all(
            from aur in AccountUserRole,
              where: aur.account_user_id == ^au_b.id and aur.role_id == ^owner_role.id
          )

          send(test_pid, {:locked, self()})

          receive do
            :release -> {:ok, :removed}
          end
        end)
      end)

    assert_receive {:locked, p1_pid}, 5_000

    # Process 2 (owner B, per its stale scope) tries to remove Owner from A.
    p2 = Task.async(fn -> Authorization.set_member_roles(scope_b, au_a.id, []) end)

    # It is blocked on the account lock while process 1 holds it.
    assert Task.yield(p2, 300) == nil

    send(p1_pid, :release)
    assert {:ok, {:ok, :removed}} = Task.yield(p1, 5_000)

    assert {:ok, result} = Task.yield(p2, 5_000)
    assert result in [{:error, :unauthorized}, {:error, :last_owner}]

    owners =
      Repo.all(
        from aur in AccountUserRole,
          where: aur.role_id == ^owner_role.id,
          select: aur.account_user_id
      )

    assert owners == [au_a.id]
  end
end
