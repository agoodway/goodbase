defmodule GoodBase.Spending.CategoryBackfillTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.{Repo, Spending, TestEnv}
  alias GoodBase.Spending.{Call, Categories, CategoryBackfill, Execution, Ledger, Maintenance}

  test "read-only replay detects drift without repairing or changing admission" do
    Repo.insert_all("spending_buckets", [%{key: "synthetic", exposure: %{"money" => 1}}])

    Repo.transaction(fn ->
      Ledger.lock()
      refute Maintenance.balanced?()
      assert Repo.aggregate("spending_buckets", :count) == 1
    end)
  end

  test "slugs are explicit and collision free" do
    assert Categories.reserved() == ~w(agent support search other)

    for invalid <- [["agent"], ["x", "x"], ["A"], [1], ["x\n"], [String.duplicate("x", 33)]] do
      TestEnv.put_env_on_exit(:goodbase, Spending, categories: invalid)
      assert_raise ArgumentError, &Categories.validate!/0
    end

    TestEnv.put_env_on_exit(:goodbase, Spending, categories: ["custom_1"])
    assert "custom_1" in Categories.all()
  end

  test "bounded restart preserves old periods and skips empty cancellations" do
    account = Ecto.UUID.generate()

    execution =
      Repo.insert!(%Execution{
        account_id: account,
        operation: "demo",
        user_id: Ecto.UUID.generate(),
        membership_id: Ecto.UUID.generate(),
        origin: "old",
        binding: "old",
        ceilings: %{}
      })

    for {state, day} <- [
          {"cancelled", ~D[2025-01-10]},
          {"uncertain", ~D[2025-01-11]},
          {"confirmed", ~D[2025-02-01]}
        ] do
      Repo.insert!(%Call{
        execution_id: execution.id,
        effect: state,
        digest: "old",
        period: day,
        state: state,
        quote: %{},
        allocations: [],
        units: if(state == "cancelled", do: %{}, else: %{"money" => 3}),
        inserted_at: Ledger.now()
      })
    end

    opts = [operations: %{"demo" => "other"}, limit: 1]
    assert {:ok, 1} = CategoryBackfill.run(opts)
    assert {:error, :conflict} = CategoryBackfill.run(operations: %{"demo" => "agent"})
    for _ <- 1..3, do: assert({:ok, 1} = CategoryBackfill.run(opts))
    assert {:ok, 0} = CategoryBackfill.run(opts)

    assert %{allocations: [], revision: 1, category: "other"} =
             Repo.get_by!(Call, state: "cancelled")

    call = Repo.get_by!(Call, state: "uncertain")
    assert "month/2025-01-01/financial/#{account}/total" in call.allocations

    assert "month/2025-02-01/financial/#{account}/category/other" in Repo.get_by!(Call,
             state: "confirmed"
           ).allocations

    Repo.update!(Ecto.Changeset.change(call, allocations: Enum.take(call.allocations, 1)))
    assert {:error, :conflict} = CategoryBackfill.run(opts)
    Repo.update!(Ecto.Changeset.change(Repo.get!(Call, call.id), allocations: call.allocations))

    Ledger.transition(call, "confirmed", %{units: %{"money" => 1}})

    assert {:ok, :balanced} =
             Spending.verify(user_scope_fixture(superadmin_fixture()), false, "verify")
  end
end
