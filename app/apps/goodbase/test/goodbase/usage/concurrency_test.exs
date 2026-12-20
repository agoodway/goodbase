defmodule GoodBase.Usage.ConcurrencyTest do
  use ExUnit.Case, async: false
  import GoodBase.AccountsFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Repo, Usage}

  test "independent connections race for the last unit" do
    account =
      Sandbox.unboxed_run(Repo, fn ->
        account = account_fixture()

        Repo.query!(
          "INSERT INTO account_profile_overrides (id,account_id,key,value,inserted_at,updated_at) VALUES (gen_random_uuid(),$1,'usage.api','{\"value\":1}',now(),now())",
          [Ecto.UUID.dump!(account.id)]
        )

        account
      end)

    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Repo.delete!(account) end) end)
    parent = self()

    tasks =
      for event <- ["first", "second"] do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(parent, {:ready, self()})

            receive do
              :go -> Usage.reserve(account.id, "usage.api", 1, event)
            end
          end)
        end)
      end

    for task <- tasks do
      pid = task.pid
      assert_receive {:ready, ^pid}, 3000
    end

    for task <- tasks, do: send(task.pid, :go)
    assert [error: :limit_exceeded, ok: _] = Enum.sort(Task.await_many(tasks))

    Sandbox.unboxed_run(Repo, fn ->
      assert {:ok, %{current: 0, reserved: 1, remaining: 0}} =
               Usage.status(account.id, "usage.api", DateTime.utc_now())
    end)
  end
end
