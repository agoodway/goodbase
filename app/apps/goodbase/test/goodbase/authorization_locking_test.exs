defmodule GoodBase.AuthorizationLockingTest do
  # Two real connections, so the sandbox is switched to :auto. Not async: the
  # mode is global. Every row created here is deleted in on_exit.
  use ExUnit.Case, async: false

  import Ecto.Query
  import GoodBase.{AccountsFixtures, AuthorizationFixtures}

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts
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

  test "a concurrent role promotion blocks a delegate's lock until committed, then rejects it" do
    account = account_fixture()
    owner = user_fixture()
    delegate = user_fixture()
    target = user_fixture()

    on_exit(fn ->
      Repo.delete_all(from a in Account, where: a.id == ^account.id)
      Repo.delete_all(from u in User, where: u.id in ^[owner.id, delegate.id, target.id])
    end)

    account_user_fixture(owner, account, :owner)
    lock_role = role_fixture(account, permissions: ["members:lock"])
    delegate_au = account_user_fixture(delegate, account, nil)
    assign_role(delegate_au, lock_role)
    target_au = account_user_fixture(target, account, nil)
    admin_role = Authorization.template_role(account.id, "admin")

    owner_scope = account_scope_fixture(owner, account)
    delegate_scope = account_scope_fixture(delegate, account)
    test_pid = self()

    promote =
      Task.async(fn ->
        Authorization.change_permissions(owner_scope, "members:assign_roles", fn _resolved ->
          Repo.insert!(%AccountUserRole{
            account_id: account.id,
            account_user_id: target_au.id,
            role_id: admin_role.id
          })

          send(test_pid, {:holding_lock, self()})

          receive do
            :release -> {:ok, :promoted}
          end
        end)
      end)

    assert_receive {:holding_lock, promote_pid}, 5_000

    lock_task = Task.async(fn -> Accounts.lock_account_member(delegate_scope, target_au.id) end)
    assert Task.yield(lock_task, 300) == nil

    send(promote_pid, :release)
    assert {:ok, {:ok, :promoted}} = Task.yield(promote, 5_000)
    assert {:ok, {:error, :unauthorized}} = Task.yield(lock_task, 5_000)
    assert {:ok, %{locked_at: nil}} = Accounts.get_account_member(account.id, target_au.id)
  end
end
