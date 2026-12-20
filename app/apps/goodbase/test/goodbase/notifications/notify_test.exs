defmodule GoodBase.Notifications.NotifyTest do
  use GoodBase.DataCase, async: true

  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures

  alias GoodBase.Notifications
  alias GoodBase.Notifications.Notification

  setup do
    account = account_fixture()
    [a, b, actor] = for _ <- 1..3, do: user_fixture()
    for u <- [a, b, actor], do: account_user_fixture(u, account, :member)
    %{account: account, a: a, b: b, actor: actor}
  end

  defp rows(account_id),
    do: Repo.all(from n in Notification, where: n.account_id == ^account_id)

  defp deliver_runs do
    Repo.one(
      from r in "runs",
        prefix: "pgflow",
        where: r.flow_slug == "notification_deliver",
        select: count()
    )
  end

  test "notifies members with their own deliveries", %{account: account, a: a, b: b} do
    scope_b = account_scope_fixture(b, account)

    {:ok, _} =
      Notifications.update_preferences(scope_b, [
        %{kind: "fixture:ping", channel: :email, delivery: :digest}
      ])

    assert {:ok, 2} =
             Notifications.notify(account.id, "fixture:ping", [a.id, b.id],
               subject: {"thing", 42},
               params: %{"n" => 1}
             )

    by_user = Map.new(rows(account.id), &{&1.user_id, &1})
    assert by_user[a.id].email == :immediate
    assert by_user[b.id].email == :digest
    assert by_user[a.id].subject_id == "42"
    assert by_user[a.id].params == %{"n" => 1}
    assert by_user[a.id].inserted_at
  end

  test "skips the actor, non-members and unknown or malformed ids", ctx do
    outsider = user_fixture()

    assert {:ok, 1} =
             Notifications.notify(
               ctx.account.id,
               "fixture:ping",
               [ctx.a.id, ctx.actor.id, outsider.id, Ecto.UUID.generate(), "nope", ctx.a.id],
               actor_user_id: ctx.actor.id
             )

    assert [%{user_id: user_id, actor_user_id: actor_id}] = rows(ctx.account.id)
    assert user_id == ctx.a.id
    assert actor_id == ctx.actor.id
  end

  test "skips locked members without clearing their preferences", %{account: account, a: a, b: b} do
    owner = user_fixture()
    account_user_fixture(owner, account, :owner)
    owner_scope = account_scope_fixture(owner, account)
    scope_a = account_scope_fixture(a, account)

    {:ok, _} =
      Notifications.update_preferences(scope_a, [
        %{kind: "fixture:ping", channel: :email, delivery: :digest}
      ])

    membership_a = GoodBase.Accounts.get_account_user(a, account)
    {:ok, _} = GoodBase.Accounts.lock_account_member(owner_scope, membership_a.id)

    assert {:ok, 1} = Notifications.notify(account.id, "fixture:ping", [a.id, b.id])
    assert [%{user_id: user_id}] = rows(account.id)
    assert user_id == b.id

    {:ok, _} = GoodBase.Accounts.unlock_account_member(owner_scope, membership_a.id)
    assert {:ok, 1} = Notifications.notify(account.id, "fixture:ping", [a.id])
    assert Enum.find(rows(account.id), &(&1.user_id == a.id)).email == :digest
  end

  test "a kind with a permission reaches only its holders", %{account: account, a: a} do
    owner = user_fixture()
    account_user_fixture(owner, account, :owner)
    owner_scope = account_scope_fixture(owner, account)
    holder = user_fixture()
    holder_au = account_user_fixture(holder, account, nil)
    assign_role(holder_au, role_fixture(account, permissions: ["fixture:restricted"]))

    assert {:ok, 2} =
             Notifications.notify(account.id, "fixture:restricted_ping", [
               a.id,
               owner.id,
               holder.id
             ])

    assert rows(account.id) |> Enum.map(& &1.user_id) |> Enum.sort() ==
             Enum.sort([owner.id, holder.id])

    assert {:ok, _} = GoodBase.Accounts.lock_account_member(owner_scope, holder_au.id)

    assert {:ok, 0} = Notifications.notify(account.id, "fixture:restricted_ping", [holder.id])
    assert Enum.count(rows(account.id), &(&1.user_id == holder.id)) == 1
  end

  test "a user with both channels off gets no row", %{account: account, a: a} do
    {:ok, _} =
      Notifications.update_preferences(account_scope_fixture(a, account), [
        %{kind: "fixture:ping", channel: :email, delivery: :off},
        %{kind: "fixture:ping", channel: :in_app, delivery: :off}
      ])

    assert {:ok, 0} = Notifications.notify(account.id, "fixture:ping", [a.id])
    assert rows(account.id) == []
  end

  test "a dedupe key creates one row; no key creates one per call", %{account: account, a: a} do
    assert {:ok, 1} = Notifications.notify(account.id, "fixture:ping", [a.id], dedupe_key: "k")
    assert {:ok, 0} = Notifications.notify(account.id, "fixture:ping", [a.id], dedupe_key: "k")
    assert {:ok, 1} = Notifications.notify(account.id, "fixture:ping", [a.id])
    assert {:ok, 1} = Notifications.notify(account.id, "fixture:ping", [a.id])
    assert length(rows(account.id)) == 3
  end

  test "enqueues one delivery job per call that created rows", %{account: account, a: a, b: b} do
    before = deliver_runs()
    {:ok, 2} = Notifications.notify(account.id, "fixture:ping", [a.id, b.id])
    {:ok, 0} = Notifications.notify(account.id, "fixture:ping", [])
    assert deliver_runs() == before + 1
  end

  test "a caller's rollback leaves no rows and no job", %{account: account, a: a} do
    before = deliver_runs()

    assert {:error, :boom} =
             Repo.transaction(fn ->
               {:ok, 1} = Notifications.notify(account.id, "fixture:ping", [a.id])
               Repo.rollback(:boom)
             end)

    assert rows(account.id) == []
    assert deliver_runs() == before
  end

  test "deliveries are fixed at creation", %{account: account, a: a} do
    {:ok, 1} = Notifications.notify(account.id, "fixture:ping", [a.id])

    {:ok, _} =
      Notifications.update_preferences(account_scope_fixture(a, account), [
        %{kind: "fixture:ping", channel: :email, delivery: :off}
      ])

    assert [%{email: :immediate}] = rows(account.id)
  end

  test "an unknown kind or option raises", %{account: account, a: a} do
    assert_raise ArgumentError, ~r/unknown notification kind/, fn ->
      Notifications.notify(account.id, "fixture:pong", [a.id])
    end

    assert_raise ArgumentError, ~r/unknown notify options/, fn ->
      Notifications.notify(account.id, "fixture:ping", [a.id], colour: :red)
    end
  end

  test "emits telemetry with counts and no params", %{account: account, a: a} do
    ref =
      :telemetry_test.attach_event_handlers(self(), [[:goodbase, :notifications, :notify, :stop]])

    on_exit(fn -> :telemetry.detach(ref) end)

    {:ok, 1} = Notifications.notify(account.id, "fixture:ping", [a.id], params: %{"n" => 9})

    # The handler also sees async tests' events; take this account's.
    account_id = account.id

    assert_receive {[:goodbase, :notifications, :notify, :stop], ^ref, %{count: 1},
                    %{account_id: ^account_id} = metadata}

    assert metadata == %{account_id: account_id, kind: "fixture:ping"}
  end
end
