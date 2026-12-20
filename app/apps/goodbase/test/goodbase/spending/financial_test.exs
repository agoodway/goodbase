defmodule GoodBase.Spending.FinancialTest do
  use ExUnit.Case, async: false
  import GoodBase.AccountsFixtures
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Authorization, Repo, Spending, SpendingFixtures}

  alias GoodBase.AccountProfiles.{Override, Store}

  alias GoodBase.Spending.{
    Call,
    CategoryBackfill,
    Execution,
    Financial,
    Gate,
    Ledger,
    Settlement,
    Window
  }

  @total "spending.monthly.total"
  @agent "spending.monthly.category.agent"
  setup do
    :ok = Sandbox.checkout(Repo)
    SpendingFixtures.install(%{"demo" => SpendingFixtures.operation("agent")})
    admin = user_scope_fixture(superadmin_fixture())
    user = user_fixture()
    a = account_fixture()
    account_user_fixture(user, a, :owner)
    {:ok, s} = Authorization.load_scope(user_scope_fixture(user), a)

    for target <- [
          "installation",
          "principal/" <> user.id,
          "account/" <> a.id,
          "operation/" <> a.id <> "/demo",
          "provider/recording",
          "sku/tiny"
        ] do
      assert {:ok, 1} =
               Spending.set_policy(admin, target, 0, %{"money" => 500, "calls" => 100}, "test")
    end

    %{scope: s, account: a.id, admin: admin}
  end

  defp put(c, key, n, expiry \\ nil),
    do:
      Repo.insert!(%Override{
        account_id: c.account,
        key: key,
        value: %{"value" => n},
        expires_at: expiry
      })

  defp open(c) do
    {:ok, id} = Spending.open(c.scope, "demo", Ecto.UUID.generate())
    id
  end

  defp bucket(c, suffix),
    do:
      Window.bucket("monthly", DateTime.to_date(Ledger.now()), "financial/#{c.account}/#{suffix}")

  defp exposure(c, suffix),
    do:
      Repo.one(
        from b in "spending_buckets", where: b.key == ^bucket(c, suffix), select: b.exposure
      )

  test "the post-lock database clock fences an expired delegation", %{scope: scope} do
    op = SpendingFixtures.operation("agent")
    expired = %{scope | execution: %{grant: %{expires_at: Ledger.now()}}}

    assert {:error, :forbidden} =
             Repo.transaction(fn -> Financial.read(expired, op) end)
  end

  test "monthly category exhaustion rejects even with total headroom and rolls back all counters",
       c do
    put(c, @total, 100)
    put(c, @agent, 75)
    id = open(c)
    for i <- 1..7, do: assert({:ok, :success, _} = Spending.call(c.scope, id, i, 10))
    assert {:error, :period_limit, %{window: "monthly"}} = Spending.call(c.scope, id, 8, 5)
    assert exposure(c, "total")["money"] == 70
    assert exposure(c, "category/agent")["money"] == 70
    assert Repo.aggregate(Call, :count) == 7
    assert {:ok, :balanced} = Spending.verify(c.admin, false, "verify")
  end

  test "pinned estimate, independent profile edits and stale claim release", c do
    row = put(c, @total, 10)
    id = open(c)
    assert Repo.get!(Execution, id).category == "agent"
    assert {:ok, {:reserved, a}} = Gate.reserve(c.scope, id, 1, 2)
    assert a.profile_id == (Store.profile(c.account) && Store.profile(c.account).id)
    assert is_binary(a.quote["financial"]["fingerprint"])
    put(c, "usage.api", 0)
    assert {:ok, {sending, _}} = Gate.claim(c.scope, a, 2)
    Repo.delete!(row)

    assert {:ok, _} =
             Settlement.finalize(sending, {:confirmed, :ok, %{"tokens" => 2}, "provider-1"})

    assert {:error, :period_limit, _} = Spending.call(c.scope, id, 2, 2)
    assert {:ok, {:reserved, b}} = Gate.reserve(c.scope, open(c), 3, 4)
    put(c, @total, 100)
    assert {:error, :stale} = Gate.claim(c.scope, b, 4)
    assert {:ok, :done} = Settlement.cancel(b.id)
    assert exposure(c, "total")["money"] == 2
    assert {:ok, :balanced} = Spending.verify(c.admin, false, "verify")
  end

  test "expired temporary raise cannot reach transport and zero blocks", c do
    put(c, @total, 0)
    row = put(c, @total, 10, DateTime.add(Ledger.now(), 10))
    id = open(c)
    assert {:ok, {:reserved, call}} = Gate.reserve(c.scope, id, 1, 0)
    Repo.update!(Ecto.Changeset.change(row, expires_at: Ledger.now()))
    assert {:error, :stale} = Gate.claim(c.scope, call, 0)
    Settlement.cancel(call.id)
    assert {:error, :period_limit, _} = Spending.call(c.scope, id, 2, 0)
    refute_received {:sent, _, _, _, _}
  end

  test "unconfirmed holds retain exposure and a correction never duplicates thresholds", c do
    put(c, @total, 10)
    id = open(c)
    assert {:error, :uncertain, %{id: call_id}} = Spending.call(c.scope, id, 1, :unknown)
    assert {:error, :period_limit, _} = Spending.call(c.scope, id, 2, 0)
    assert exposure(c, "total")["money"] == 10
    call = Repo.get!(Call, call_id)

    assert {:ok, _} =
             Spending.resolve(
               c.admin,
               call_id,
               call.revision,
               :unbilled,
               "provider-ref",
               "verified"
             )

    assert {:ok, :success, _} = Spending.call(c.scope, id, 2, 10)

    assert Repo.aggregate(
             from(a in "spending_alerts",
               where: like(a.key, "month/%/financial/%/total/money/%")
             ),
             :count
           ) == 2

    assert {:ok, :balanced} = Spending.verify(c.admin, false, "verify")
  end

  test "changing category cannot reclassify an existing execution", c do
    id = open(c)
    SpendingFixtures.install(%{"demo" => SpendingFixtures.operation("other")})
    assert {:error, :conflict, _} = Spending.call(c.scope, id, 1, 0)
    refute_received {:sent, _, _, _, _}
  end

  test "legacy executions keep their HMAC and gain allocations before replay", c do
    id = open(c)
    assert {:ok, :success, %{id: call_id}} = Spending.call(c.scope, id, 1, 2)
    assert_received {:sent, _, _, _, _}
    exec = Repo.get!(Execution, id)
    pinned = Map.reject(exec.ceilings, fn {k, _} -> String.starts_with?(k, "financial/") end)
    Repo.update!(Ecto.Changeset.change(exec, category: nil, ceilings: pinned))
    call = Repo.get!(Call, call_id)
    old = Enum.reject(call.allocations, &String.contains?(&1, "/financial/"))

    Repo.update!(
      Ecto.Changeset.change(call,
        allocations: old,
        category: nil,
        quote: Map.drop(call.quote, ["financial", "financial_limits"])
      )
    )

    Repo.delete_all(from b in "spending_buckets", where: like(b.key, "month/%/financial/%"))

    Repo.query!(
      "UPDATE spending_journal SET details=jsonb_set(details,'{buckets}',to_jsonb($1::text[])) WHERE subject=$2",
      [old, call_id]
    )

    assert {:ok, 2} = CategoryBackfill.run(operations: %{"demo" => "agent"})
    assert {:existing, %{id: ^call_id}} = Spending.call(c.scope, id, 1, 2)
    assert {:ok, :balanced} = Spending.verify(c.admin, false, "verify")
    refute_received {:sent, _, _, _, _}
  end

  test "a second SKU cannot evade the same monthly category", c do
    put(c, @agent, 10)

    SpendingFixtures.install(%{
      "demo" => SpendingFixtures.operation("agent"),
      "alternate" => SpendingFixtures.operation("agent", %{sku: "large"})
    })

    for target <- ["sku/large", "operation/#{c.account}/alternate"] do
      assert {:ok, 1} =
               Spending.set_policy(c.admin, target, 0, %{"money" => 500, "calls" => 100}, "test")
    end

    assert {:ok, :success, _} = Spending.call(c.scope, open(c), 1, 10)
    assert_received {:sent, _, _, _, _}
    assert {:ok, id} = Spending.open(c.scope, "alternate", Ecto.UUID.generate())
    assert {:error, :period_limit, %{window: "monthly"}} = Spending.call(c.scope, id, 1, 10)
    assert exposure(c, "category/agent")["money"] == 10
    refute_received {:sent, _, _, _, _}
  end

  test "failure on the second monthly bucket rolls back allocation and journal", c do
    Repo.query!(
      "ALTER TABLE spending_buckets ADD CONSTRAINT reject_total CHECK (key NOT LIKE 'month/%/financial/%/total')"
    )

    assert_rolled_back(c)
  end

  test "a failed financial threshold outbox insert cannot commit the hold", c do
    put(c, @total, 10)

    Repo.query!(
      "ALTER TABLE spending_alerts ADD CONSTRAINT reject_threshold CHECK (key NOT LIKE 'month/%/financial/%/total/money/%')"
    )

    assert_rolled_back(c)
  end

  defp assert_rolled_back(c) do
    id = open(c)
    before = Repo.aggregate("spending_journal", :count)
    assert {:error, :unavailable, %{}} = Spending.call(c.scope, id, 1, 10)
    assert Repo.aggregate(Call, :count) == 0
    assert Repo.aggregate("spending_buckets", :count) == 0
    assert Repo.aggregate("spending_journal", :count) == before
    refute_received {:sent, _, _, _, _}
  end

  test "overrun crosses both pinned thresholds without dropping liability", c do
    put(c, @total, 15)
    id = open(c)
    assert {:ok, :success, _} = Spending.call(c.scope, id, 1, 16)
    assert exposure(c, "total")["money"] == 16

    for n <- [80, 100] do
      key = bucket(c, "total") <> "/money/#{n}"
      assert Repo.exists?(from a in "spending_alerts", where: a.key == ^key)
    end

    assert {:error, :paused, _} = Spending.call(c.scope, id, 2, 0)
  end
end
