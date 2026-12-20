defmodule GoodBase.AccountProfiles.FinancialTest do
  use GoodBase.DataCase, async: false
  alias GoodBase.{AccountProfiles, AccountProfilesFixtures, Spending, TestEnv, Usage}
  alias GoodBase.AccountProfiles.Alerts.Job
  alias GoodBase.AccountProfiles.{Catalog, Command, Financial, Query, Reconciler, Resolver, Store}
  alias GoodBase.Spending.{Ledger, Window}
  @total "spending.monthly.total"
  @agent "spending.monthly.category.agent"
  @custom "spending.monthly.category.custom"
  setup do
    TestEnv.put_env_on_exit(:goodbase, Spending, categories: ["custom"])
    AccountProfilesFixtures.install!()
  end

  test "exact integer USD settings never enter Usage", ctx do
    for key <- [@total, @custom, @agent] do
      for value <- [0, 9_007_199_254_740_991, "unlimited"],
          do: assert(:ok == Catalog.validate(key, value))

      for value <- [nil, 1.0, -1, 9_007_199_254_740_992, "0"],
          do: assert({:error, _} = Catalog.validate(key, value))

      assert {:error, :invalid_meter} = Usage.status(ctx.account.id, key, Ledger.now())
    end

    assert {:error, _} = Catalog.validate(@agent <> "x", 1)
    assert :ok = Catalog.validate("alerts", %{"spending_thresholds" => true})
    assert {:error, _} = Catalog.validate("alerts", %{"spending_thresholds" => 1})
    TestEnv.put_env_on_exit(:goodbase, Spending, categories: ["agent"])
    assert_raise ArgumentError, &Catalog.definitions/0
  end

  test "all layers win independently in order" do
    {:ok, d} = Catalog.fetch(@total)

    layers = [
      :locks,
      :temporary,
      :permanent,
      :profile_admin,
      :profile_file,
      :global,
      :installation
    ]

    for i <- 0..6 do
      values = Map.new(Enum.drop(layers, i), &{&1, %{@total => 0}})
      assert {:ok, decision} = Resolver.decide(d, values)
      assert decision.source == Enum.at(layers, i)
    end
  end

  test "default profile, locks and account expiry isolate fingerprints", ctx do
    id = ctx.account.id

    opts = [
      default: "standard",
      profiles: [
        %{
          key: "standard",
          label: "Standard",
          ownership: :customizable,
          values: %{
            @total => 100_000_000_000,
            @agent => 75_000_000_000,
            "spending.monthly.category.support" => 20_000_000_000,
            "spending.monthly.category.search" => 15_000_000_000
          }
        }
      ],
      locks: %{@agent => 0}
    ]

    assert {:ok, _} = Reconciler.apply(1, opts)
    at = Ledger.now()
    assert {:ok, initial} = Financial.snapshot(id, "agent", at)
    assert initial.profile_id == Store.profile(id).id
    assert initial.total.value == 100_000_000_000
    assert initial.category.locked and initial.category.value == 0
    expires = DateTime.add(at, 300)

    cmd = %Command{
      action: "set_temporary",
      key: @total,
      value: "unlimited",
      reason: "test",
      account_id: id,
      expires_at: expires
    }

    assert {:ok, p} = AccountProfiles.preview(ctx.operator, cmd)
    apply_cmd(ctx, %{cmd | key: "usage.api", value: 4})
    assert {:error, :stale_preview} = AccountProfiles.apply_change(ctx.operator, cmd, p.token)
    assert {:ok, same} = Financial.snapshot(id, "agent", at)
    assert same.fingerprint == initial.fingerprint
    apply_cmd(ctx, cmd)
    assert {:ok, raised} = Financial.snapshot(id, "agent", at)
    assert raised.total.value == "unlimited"
    assert raised.fingerprint != initial.fingerprint
    assert {:ok, expired} = Financial.snapshot(id, "agent", expires)
    assert expired.fingerprint == initial.fingerprint

    for action <- ~w(read_usage list_visible_expirations read_effective_profile) do
      assert {:ok, %{total: 0}} =
               AccountProfiles.query(ctx.member, %Query{action: action, key: @total})
    end
  end

  test "reject removed category in persisted policies until cleared", ctx do
    cmd = %Command{
      action: "set_permanent",
      account_id: ctx.account.id,
      key: @custom,
      value: 3,
      reason: "test"
    }

    apply_cmd(ctx, cmd)
    TestEnv.put_env_on_exit(:goodbase, Spending, [])
    assert {:error, _} = Reconciler.dry_run(AccountProfilesFixtures.config())
    assert {:error, _} = Reconciler.apply(1, AccountProfilesFixtures.config())
    apply_cmd(ctx, %{cmd | action: "reset_override"})
    assert {:ok, _} = Reconciler.dry_run(AccountProfilesFixtures.config())
  end

  test "preview observes current month exposure without changing it", ctx do
    id = ctx.account.id
    key = Window.bucket("monthly", DateTime.to_date(Ledger.now()), "financial/#{id}/total")
    Repo.insert_all("spending_buckets", [%{key: key, exposure: %{"money" => 5}}])
    cmd = %Command{action: "set_permanent", account_id: id, key: @total, value: 3, reason: "test"}
    assert {:ok, p} = AccountProfiles.preview(ctx.operator, cmd)
    assert :over_limit in p.warnings
    assert [%{"money" => 5}] == Repo.all(from b in "spending_buckets", select: b.exposure)
  end

  test "customizable reset and retiring default retain the selected financial profile", ctx do
    id = ctx.account.id
    opts = AccountProfilesFixtures.config()
    managed = Store.profile(id)

    assert {:error, :file_owned} =
             AccountProfiles.preview(ctx.operator, %Command{
               action: "reset",
               profile_id: managed.id
             })

    assert {:ok, _} = Reconciler.apply(1, Keyword.put(opts, :default, "partner"))
    partner = Store.profile(id)

    apply_cmd(ctx, %Command{
      action: "set_operation",
      profile_id: partner.id,
      key: @total,
      value: 42
    })

    assert {:ok, %{total: %{value: 42}}} = Financial.snapshot(id, "agent", Ledger.now())
    apply_cmd(ctx, %Command{action: "reset", profile_id: partner.id})
    assert {:ok, %{total: %{value: "unlimited"}}} = Financial.snapshot(id, "agent", Ledger.now())

    assert {:ok, _} =
             Reconciler.apply(2, Keyword.put(opts, :profiles, Enum.take(opts[:profiles], 1)))

    assert Store.profile(id).state == "orphaned"
    assert {:ok, snapshot} = Financial.snapshot(id, "agent", Ledger.now())
    assert snapshot.profile_id == partner.id
  end

  test "snapshot and profile values independently block category removal", ctx do
    assert {:ok, _} =
             Reconciler.apply(
               1,
               Keyword.put(AccountProfilesFixtures.config(), :locks, %{@custom => 0})
             )

    TestEnv.put_env_on_exit(:goodbase, Spending, [])
    assert {:error, {:unknown_key, @custom}} = Reconciler.dry_run()
    TestEnv.put_env_on_exit(:goodbase, Spending, categories: ["custom"])
    assert {:ok, _} = Reconciler.apply(2, AccountProfilesFixtures.config())
    apply_cmd(ctx, %Command{action: "edit", profile_id: ctx.custom.id, values: %{@custom => 10}})
    TestEnv.put_env_on_exit(:goodbase, Spending, [])
    assert {:error, {:unknown_key, @custom}} = Reconciler.dry_run()
    apply_cmd(ctx, %Command{action: "edit", profile_id: ctx.custom.id, values: %{}})
    assert {:ok, _} = Reconciler.dry_run()
  end

  test "ordinary members and admins receive no financial reminders or expiration notices", ctx do
    at = Ledger.now()
    expiry = DateTime.add(at, 60)

    apply_cmd(ctx, %Command{
      action: "update_alert_policy",
      account_id: ctx.account.id,
      value: %{"expiration" => true, "reminders" => [120], "recipients" => ["admins"]}
    })

    apply_cmd(ctx, %Command{
      action: "set_temporary",
      account_id: ctx.account.id,
      key: @total,
      value: 100,
      expires_at: expiry,
      reason: "test"
    })

    Job.run(at)
    Job.run(expiry)
    refute Enum.any?(Repo.all(GoodBase.Notifications.Notification), &(&1.params["key"] == @total))
  end

  defp apply_cmd(ctx, cmd) do
    assert {:ok, p} = AccountProfiles.preview(ctx.operator, cmd)
    assert {:ok, _} = AccountProfiles.apply_change(ctx.operator, cmd, p.token)
  end
end
