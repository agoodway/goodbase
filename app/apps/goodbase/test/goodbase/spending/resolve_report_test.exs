defmodule GoodBase.Spending.ResolveReportTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.AccountProfiles.{Assignment, Profile}
  alias GoodBase.{Authorization, Spending, SpendingFixtures, TestEnv}
  alias GoodBase.Spending.{Call, CategoryBackfill, Control, Execution, Ledger, Report, Settlement}

  @opts %{from: ~D[2025-01-01], to: ~D[2025-01-31], page: 1, page_size: 1}

  setup do
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    {:ok, member} = Authorization.load_scope(user_scope_fixture(user), account)
    admin = user_scope_fixture(superadmin_fixture())

    execution =
      Repo.insert!(%Execution{
        account_id: account.id,
        user_id: user.id,
        membership_id: member.account_user.id,
        operation: "demo",
        origin: "origin",
        binding: "binding",
        ceilings: %{},
        category: "agent"
      })

    profile = Ecto.UUID.generate()
    call = insert_call(execution, profile, "uncertain")

    %{
      admin: admin,
      member: member,
      execution: execution,
      profile: {:profile, profile},
      call: call,
      target: {:account, account.id}
    }
  end

  defp insert_call(execution, profile, state) do
    op = SpendingFixtures.operation("agent")
    quote = Map.merge(SpendingFixtures.quote(op), %{"sku" => op.sku})
    quote = if profile, do: Map.put(quote, "financial", "fingerprint"), else: quote

    Repo.insert!(%Call{
      execution_id: execution.id,
      category: "agent",
      profile_id: profile,
      effect: Ecto.UUID.generate(),
      digest: "digest",
      period: @opts.from,
      state: state,
      quote: quote,
      allocations: [],
      units: SpendingFixtures.receipt(state).units,
      inserted_at: Ledger.now()
    })
  end

  test "an operator reading through membership receives the member projection", %{
    admin: admin,
    member: member,
    target: target
  } do
    account_user_fixture(admin.user, member.account, :owner)
    {:ok, scope} = Authorization.load_scope(admin, member.account)
    assert {:ok, %{items: [item]}} = Report.calls(scope, target, @opts)
    refute Map.has_key?(item, :evidence)
    refute Map.has_key?(item, :profile_id)
  end

  test "historical corrections retain original profile and redact member details", %{
    admin: a,
    member: m,
    call: c,
    target: t,
    profile: p
  } do
    assert {:ok, %{revision: 2}} = Spending.resolve(a, c.id, 1, :estimate, "missing", "review")
    assert {:ok, %{totals: %{estimated: 10, exposure: 10}}} = Report.summary(a, p, @opts)
    assert {:error, :stale} = Spending.resolve(a, c.id, 1, :unbilled, "bill", "review")
    next = Repo.insert!(%Profile{key: "changed", label: "Changed"})
    Repo.insert!(%Assignment{account_id: m.account.id, profile_id: next.id})
    assert {:ok, %{totals: %{exposure: 0}}} = Report.summary(a, {:profile, next.id}, @opts)

    assert {:ok, _} =
             Spending.resolve(a, c.id, 2, {:confirmed, %{"tokens" => 3}}, "bill", "review")

    assert {:error, :conflict} = Spending.resolve(a, c.id, 3, :unbilled, "bill", "review")
    assert {:ok, %{totals: %{confirmed: 3, exposure: 3}}} = Report.summary(a, p, @opts)

    assert {:ok, 1} = CategoryBackfill.run(operations: %{"demo" => "agent"})
    assert Repo.reload!(c).revision == 4

    assert {:ok,
            %{
              items: [
                %{prior_units: %{"money" => 10}, revised_units: %{"money" => 3}, evidence: "bill"}
              ]
            }} = Report.calls(a, p, @opts)

    assert {:ok, %{items: [item]}} = Report.calls(m, t, @opts)
    refute Map.has_key?(item, :evidence)
    refute Map.has_key?(item, :prior_units)
    assert {:error, :forbidden} = Report.calls(m, p, @opts)
    assert {:error, :forbidden} = Report.summary(m, {:account, Ecto.UUID.generate()}, @opts)

    assert {:error, :forbidden} =
             Report.summary(%{a | impersonator: m.user}, :installation, @opts)
  end

  test "coverage uses reviewed dates even without receipts", %{admin: admin} do
    TestEnv.put_env_on_exit(:goodbase, Spending,
      provider_coverage: %{"legacy" => ~D[2025-01-10], "pending" => nil}
    )

    assert {:ok,
            %{
              coverage: %{
                providers: [
                  %{
                    provider: "legacy",
                    start: ~D[2025-01-10],
                    gap: {~D[2025-01-01], ~D[2025-01-09]}
                  },
                  %{provider: "pending", start: nil, gap: {~D[2025-01-01], ~D[2025-01-31]}}
                ]
              }
            }} = Report.summary(admin, {:account, account_fixture().id}, @opts)
  end

  test "separates states, legacy gaps and pages", %{admin: a, execution: e, target: t} do
    for state <- ~w(reserved sending cancelled unbilled), do: insert_call(e, nil, state)

    assert {:ok,
            %{
              totals: %{
                held: 20,
                uncertain: 10,
                calls: 3,
                reserved_count: 1,
                cancelled_count: 1,
                exposure: 30
              },
              coverage: %{unknown_count: 4}
            }} = Report.summary(a, t, @opts)

    assert {:ok, %{items: [first], next_page: 2, total: 5}} = Report.calls(a, t, @opts)
    assert {:ok, %{items: [second]}} = Report.calls(a, t, %{@opts | page: 2})
    assert first.id != second.id
    assert {:ok, %{items: [], total: 5}} = Report.calls(a, t, %{@opts | page: 6})
  end

  test "overrun pauses SKU and duplicate settlement cannot change totals", %{
    admin: a,
    call: c,
    target: t
  } do
    Repo.insert!(%Control{target: "sku/tiny", limits: %{"money" => 100}})
    assert {:ok, _} = Spending.resolve(a, c.id, 1, :estimate, "missing", "review")
    actual = %{"tokens" => 11}
    assert {:ok, _} = Spending.resolve(a, c.id, 2, {:confirmed, actual}, "bill", "review")
    assert Repo.get!(Control, "sku/tiny").paused
    assert {:ok, _} = Settlement.finalize(c, {:confirmed, :ok, actual, "bill"})
    assert {:ok, %{totals: %{confirmed: 11, calls: 1}}} = Report.summary(a, t, @opts)
  end

  test "audit failure and conflicting evidence preserve uncertainty", %{
    admin: a,
    call: c,
    target: t,
    execution: e
  } do
    other = insert_call(e, nil, "uncertain")
    assert {:ok, _} = Spending.resolve(a, other.id, 1, :unbilled, "free", "review")
    assert {:error, _} = Spending.resolve(a, c.id, 1, :unbilled, "free", "review")
    TestEnv.put_env_on_exit(:goodbase, GoodBase.Audit, sinks: [GoodBase.FailedAuditSink])
    assert {:error, :unavailable} = Spending.resolve(a, c.id, 1, :unbilled, "another", "review")
    assert {:ok, %{totals: %{uncertain: 10, unbilled_count: 1}}} = Report.summary(a, t, @opts)
  end
end
