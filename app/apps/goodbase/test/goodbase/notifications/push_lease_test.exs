defmodule GoodBase.Notifications.PushLeaseTest do
  use ExUnit.Case, async: false

  import GoodBase.AccountsFixtures
  import GoodBase.NotificationsFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.Scope
  alias GoodBase.Notifications.{PushDevice, PushDevices}
  alias GoodBase.Repo

  setup do
    configure_apns()
    :ok = Sandbox.checkout(Repo, sandbox: false)
    owner = unconfirmed_user_fixture()
    other = unconfirmed_user_fixture()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete!(owner)
        Repo.delete!(other)
      end)
    end)

    id = Ecto.UUID.generate()
    token = Base.encode16(:crypto.strong_rand_bytes(32))
    :ok = PushDevices.register(Scope.for_user(owner), id, token)
    device = Repo.get!(PushDevice, id)

    Repo.update!(
      Ecto.Changeset.change(device, updated_at: DateTime.add(DateTime.utc_now(), -8, :day))
    )

    %{owner: owner, other: other, id: id, token: token}
  end

  test "cleanup skips a registration being renewed on another connection", ctx do
    Repo.transaction(fn ->
      :ok = PushDevices.register(Scope.for_user(ctx.owner), ctx.id, ctx.token)

      cleanup =
        Task.async(fn -> Sandbox.unboxed_run(Repo, fn -> PushDevices.prune_expired(500) end) end)

      assert Task.await(cleanup) == 0
    end)

    assert PushDevices.prune_expired(500) == 0
    assert Repo.get!(PushDevice, ctx.id).user_id == ctx.owner.id
  end

  test "when renewal races another owner's claim on an expired registration, only one wins",
       ctx do
    %{owner: owner, other: other, id: id, token: token} = ctx

    tasks =
      for user <- [owner, other] do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            {PushDevices.register(Scope.for_user(user), id, token), user.id}
          end)
        end)
      end

    assert [{:ok, winner}, {{:error, :conflict}, _}] = Task.await_many(tasks) |> Enum.sort()
    assert Repo.get!(PushDevice, id).user_id == winner
  end
end
