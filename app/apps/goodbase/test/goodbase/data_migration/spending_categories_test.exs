defmodule GoodBase.DataMigration.SpendingCategoriesTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures

  alias GoodBase.DataMigration.{
    Approval,
    Dispatcher,
    Notifications,
    Operations,
    PluginSource,
    Run,
    Runner,
    Store
  }

  alias GoodBase.DataMigration.Consumers.SpendingCategories
  alias GoodBase.Plugins.Deployment
  alias GoodBase.{Spending, TestEnv}

  alias GoodBase.Spending.{
    Call,
    CategoryBackfill,
    Control,
    Execution,
    Ledger,
    Maintenance,
    Settlement
  }

  setup do
    TestEnv.put_env_on_exit(:goodbase, :extra_data_migrations,
      spending_categories: {"goodbase.spending", SpendingCategories}
    )

    configure()
    plan = PluginSource.build!(Deployment.catalog!())

    intent = %{
      environment: "money",
      generation: 1,
      deployment_id: "fixture",
      digest: "sha256:" <> plan.digest,
      plugin_fingerprint: plan.digest,
      build_id: "synthetic",
      plan_digest: plan.digest
    }

    {:ok, _} = Store.begin_deploy(intent)
    {:ok, _} = Runner.run_phase(:background, intent)
    {:ok, run} = Store.ensure_run(SpendingCategories.__data_migration__(), intent)
    %{admin: user_scope_fixture(superadmin_fixture()), run: run, intent: intent}
  end

  defp configure(overrides \\ []) do
    settings =
      Keyword.merge(
        [
          operations: %{"demo" => "other"},
          old_writers_isolated: true,
          credentials_isolated: true
        ],
        overrides
      )

    TestEnv.put_env_on_exit(:goodbase, Spending,
      category_backfill: settings,
      maintenance: [sweep: 0, reconcile: 0]
    )
  end

  defp fixture(state \\ "confirmed", allocations \\ []) do
    exec =
      Repo.insert!(%Execution{
        account_id: Ecto.UUID.generate(),
        operation: "demo",
        user_id: Ecto.UUID.generate(),
        membership_id: Ecto.UUID.generate(),
        origin: "legacy",
        binding: "old",
        ceilings: %{}
      })

    Repo.insert!(%Call{
      execution_id: exec.id,
      effect: state,
      digest: "legacy",
      period: ~D[2025-01-10],
      state: state,
      quote: %{},
      allocations: allocations,
      units: %{"money" => 4},
      inserted_at: Ledger.now()
    })
  end

  defp approve(%{admin: admin, run: run}) do
    assert {:ok, 1} = Spending.pause(admin, "installation", 0, true, "cutover")
    {:ok, row} = Operations.get(admin, run.id)
    assert {:ok, a} = Approval.authorize(admin, run, :manual, row.review)
    a
  end

  test "a live financial fence prevents supersession until audited revocation", ctx do
    a = approve(ctx)
    {:ok, row} = Operations.get(ctx.admin, ctx.run.id)
    assert row.review.summary =~ "demo → other"
    next = %{ctx.intent | generation: 2, deployment_id: "new"}
    assert {:error, :financial_fence} = Store.begin_deploy(next)
    assert {:ok, _} = Operations.command(ctx.admin, ctx.run.id, a.revision, :revoke)
    assert {:ok, _} = Store.begin_deploy(next)
  end

  test "deploy leaves an empty installation untouched and requires manual approval", ctx do
    refute Repo.get(Control, "installation")
    assert {:error, :approval_required} = Runner.step(ctx.run.id, :job)
    refute Repo.get(Control, "installation")
    approve(ctx)
    assert {:ok, %{status: :completed, progress: 0}} = Runner.step(ctx.run.id, :job)
    assert Repo.get!(Control, "installation").paused
  end

  test "drain and isolation are required before review", %{admin: admin, run: run} do
    {:ok, 1} = Spending.pause(admin, "installation", 0, true, "cutover")

    for opts <- [[credentials_isolated: false], [old_writers_isolated: false]] do
      configure(opts)
      assert {:ok, %{review: nil}} = Operations.get(admin, run.id)
    end

    configure()

    for state <- ["reserved", "sending"] do
      call = fixture(state)
      assert {:ok, %{review: nil}} = Operations.get(admin, run.id)
      Repo.delete!(call)
    end
  end

  test "a rolled back batch and replay preserve counts, monthly balances and allocations", ctx do
    call = fixture()
    assert {:ok, _} = Runner.run_phase(:background, ctx.intent)
    assert snapshot(call) == {[], [], 0}
    approve(ctx)

    assert {:error, :crash} =
             Repo.transaction(fn ->
               assert {:ok, %{progress: 2}} = Runner.step(ctx.run.id, :job)
               assert {[_, _], [4, 4], 1} = snapshot(call)
               Repo.rollback(:crash)
             end)

    assert snapshot(call) == {[], [], 0}
    assert {:ok, r} = Runner.step(ctx.run.id, :job)
    assert %{"phase" => "calls", "after_id" => _} = Run.cursor(r)
    assert {[_, _], [4, 4], 1} = after_batch = snapshot(call)
    assert {:ok, %{status: :completed, progress: 2}} = Runner.step(r.id, :job)
    assert {:error, _} = Runner.step(r.id, :job)
    assert {:ok, _} = Runner.run_phase(:background, ctx.intent)
    assert snapshot(call) == after_batch
    assert {:ok, :balanced} = Spending.verify(ctx.admin, false, "cutover")
    assert Repo.get!(Control, "installation").paused
  end

  defp snapshot(call) do
    totals = Repo.all(from b in "spending_buckets", select: b.exposure)

    {Repo.reload!(call).allocations, Enum.map(totals, & &1["money"]),
     Repo.aggregate(
       from(j in "spending_journal", where: j.event == "backfill_allocation"),
       :count
     )}
  end

  test "abandonment restores an externally broken pause without resuming the run", ctx do
    fixture()
    approve(ctx)
    Repo.update_all(Control, set: [paused: false], inc: [revision: 1])

    assert {:ok, %{status: :failed, error_code: "fence_lost"} = failed} =
             Runner.step(ctx.run.id, :job)

    assert {:ok, 1} = Notifications.sweep()
    assert {:ok, 0} = Dispatcher.enqueue_pending()
    assert {:ok, _} = Operations.command(ctx.admin, ctx.run.id, failed.revision, :revoke)
    assert %{paused: true, revision: 3} = Repo.get!(Control, "installation")
    assert {:ok, 0} = Settlement.sweep()
  end

  test "a journal change after a full batch stops the next batch without reversing history",
       ctx do
    call = fixture()

    for n <- 1..100 do
      Repo.insert!(%{call | id: nil, effect: Integer.to_string(n)})
    end

    approve(ctx)
    assert {:ok, %{progress: 100} = run} = Runner.step(ctx.run.id, :job)
    assert %{"phase" => "calls", "after_id" => _} = Run.cursor(run)
    assert {_, [396, 396], 99} = snapshot(call)
    Ledger.journal("outside", 1, "control", %{})
    assert {:ok, %{status: :failed, error_code: "journal_changed"}} = Runner.step(run.id, :job)

    assert {:ok, %{diagnostic: "The journal changed during the backfill."}} =
             Operations.get(ctx.admin, run.id)

    assert {_, [396, 396], 99} = snapshot(call)
    assert {:error, :paused} = Settlement.sweep()
  end

  test "a changed mapping, journal or pause revision invalidates approval", ctx do
    call = fixture()
    approve(ctx)
    configure(operations: %{"demo" => "agent"})

    assert {:ok, %{status: :failed, error_code: "missing_mapping"} = f1} =
             Runner.step(ctx.run.id, :job)

    configure()
    {:ok, _} = Store.transition(ctx.run.id, f1.revision, :retry, ctx.admin.user.id)
    Repo.update_all(Control, inc: [revision: 2])

    assert {:ok, %{status: :failed, error_code: "fence_lost"} = f2} =
             Runner.step(ctx.run.id, :job)

    Repo.update_all(Control, inc: [revision: -2])
    {:ok, _} = Store.transition(ctx.run.id, f2.revision, :retry, ctx.admin.user.id)
    Ledger.journal("outside", 1, "control", %{})

    assert {:ok, %{status: :failed, error_code: "journal_changed"}} =
             Runner.step(ctx.run.id, :job)

    assert snapshot(call) == {[], [], 0}
  end

  test "fence blocks writers until audited abandonment, leaving installation paused", ctx do
    call = fixture("uncertain")
    a = approve(ctx)
    assert {:error, :paused} = CategoryBackfill.run(operations: %{"demo" => "other"})
    assert {:error, :paused} = Spending.pause(ctx.admin, "installation", 1, false, "resume")
    assert {:error, :paused} = Settlement.finalize(call, :unknown)
    assert {:error, :paused} = Settlement.sweep()
    assert {:error, :paused} = Maintenance.reconcile()
    assert {:error, :paused} = Spending.verify(ctx.admin, true, "repair")

    assert {:error, :forbidden} =
             Operations.command(user_scope_fixture(), ctx.run.id, a.revision, :revoke)

    assert {:ok, r} = Operations.command(ctx.admin, ctx.run.id, a.revision, :revoke)
    assert hd(r.history).actor_id == ctx.admin.user.id
    assert Approval.latest(r.id).revoked_at
    assert {:error, :approval_required} = Runner.step(r.id, :job)
    assert {:ok, 0} = Settlement.sweep()
    assert Repo.get!(Control, "installation").paused
  end

  test "unmapped operations and resumed maintenance block review", ctx do
    fixture()
    {:ok, 1} = Spending.pause(ctx.admin, "installation", 0, true, "cutover")
    configure(operations: %{})
    assert {:ok, %{review: nil}} = Operations.get(ctx.admin, ctx.run.id)
    configure()
    {:ok, row} = Operations.get(ctx.admin, ctx.run.id)
    TestEnv.merge_keyword_env(:goodbase, Spending, maintenance: [sweep: 1])
    assert {:error, :ineligible} = Approval.authorize(ctx.admin, ctx.run, :manual, row.review)
  end

  test "the primitive cannot spend a pending approval on a substituted map", ctx do
    call = fixture()
    a = approve(ctx)

    assert {:error, :ineligible} =
             Repo.transact(fn ->
               CategoryBackfill.batch(%{"demo" => "agent"}, 100, a)
             end)

    assert snapshot(call) == {[], [], 0}
  end

  test "lost fence and an expired review cannot authorize a batch", ctx do
    fixture()
    a = approve(ctx)
    Repo.update_all("spending_category_fence", set: [approval_id: nil, expected_revision: nil])

    assert {:ok, %{status: :failed, error_code: "fence_lost"} = failed} =
             Runner.step(ctx.run.id, :job)

    {:ok, r} = Operations.command(ctx.admin, ctx.run.id, failed.revision, :revoke)
    {:ok, r} = Operations.command(ctx.admin, ctx.run.id, r.revision, :retry)
    now = Approval.now()

    expired =
      Repo.insert!(%{
        a
        | id: nil,
          revision: r.revision + 1,
          approved_at: DateTime.add(now, -90),
          expires_at: DateTime.add(now, -10)
      })

    Repo.update_all("spending_category_fence",
      set: [approval_id: expired.id, expected_revision: String.to_integer(a.journal_watermark)]
    )

    assert {:error, :approval_required} = Runner.step(ctx.run.id, :job)
    assert {:error, :paused} = Settlement.sweep()
  end

  test "additional financial allocations cannot hide behind a complete pair", ctx do
    call = fixture()
    approve(ctx)
    assert {:ok, r} = Runner.step(ctx.run.id, :job)
    current = Repo.reload!(call)

    Repo.update!(
      change(current, allocations: ["month/old/financial/conflict" | current.allocations])
    )

    assert {:ok, %{status: :failed}} = Runner.step(r.id, :job)
  end

  test "counter drift prevents completion and never repairs as a worker", ctx do
    fixture()
    approve(ctx)
    assert {:ok, r} = Runner.step(ctx.run.id, :job)
    Repo.update_all("spending_buckets", set: [exposure: %{"money" => 9}])
    assert {:ok, %{status: :failed}} = Runner.step(r.id, :job)
    assert {:error, :paused} = Settlement.sweep()
  end

  test "conflicting allocations roll back the execution change", ctx do
    call = fixture("confirmed", ["month/old/financial/conflict"])
    approve(ctx)
    assert {:ok, %{status: :failed}} = Runner.step(ctx.run.id, :job)
    refute Repo.get!(Execution, call.execution_id).category
  end
end

defmodule GoodBase.DataMigration.SpendingFenceRaceTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.DataMigration.{Approval, Store}
  alias GoodBase.DataMigration.Consumers.SpendingCategories
  alias GoodBase.Repo
  alias GoodBase.Spending.{CategoryBackfill, Control, Ledger, Maintenance, Settlement}

  test "a competing writer waits for grant commit and independent connections stay fenced" do
    name = Ecto.UUID.generate()
    parent = self()
    on_exit(fn -> db(fn -> cleanup(name) end) end)

    {:ok, task} =
      db(fn ->
        Repo.transaction(fn ->
          grant(name)

          task =
            Task.async(fn ->
              db(fn ->
                %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
                send(parent, {:writer, pid})
                Settlement.sweep()
              end)
            end)

          assert_receive {:writer, pid}, 2000
          assert blocked?(pid, System.monotonic_time(:millisecond) + 2000)
          task
        end)
      end)

    assert Task.await(task) == {:error, :paused}

    for writer <- [&Maintenance.reconcile/0, fn -> CategoryBackfill.run(operations: %{}) end] do
      assert {:error, :paused} = db(writer)
    end
  end

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp blocked?(pid, deadline) do
    %{rows: [[waiting]]} =
      Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid])

    waiting or (System.monotonic_time(:millisecond) < deadline and blocked?(pid, deadline))
  end

  defp grant(name) do
    hash = String.duplicate("f", 64)

    intent = %{
      environment: name,
      generation: 1,
      deployment_id: name,
      digest: "sha256:" <> hash,
      plugin_fingerprint: hash,
      build_id: name,
      plan_digest: hash
    }

    {:ok, _} = Store.begin_deploy(intent)

    {:ok, r} =
      Store.ensure_run(
        %{owner: name, version: 1, checksum: hash, policy: :once, phase: :background},
        intent
      )

    Repo.insert!(%Control{target: "installation", paused: true, limits: %{name => 1}})
    {_, fence} = Ledger.lock_for_review()
    now = Ledger.now()

    a =
      Repo.insert!(%Approval{
        run_id: r.id,
        revision: 2,
        actor_id: name,
        action: "manual",
        approved_at: now,
        expires_at: DateTime.add(now, 60),
        financial: true,
        input_digest: hash,
        journal_watermark: Integer.to_string(fence.journal_revision),
        fence_revision: 0
      })

    :ok = SpendingCategories.approval_granted(r, a)
  end

  defp cleanup(name) do
    Repo.transaction(fn ->
      Repo.query!(
        "UPDATE spending_category_fence SET approval_id=NULL, expected_revision=NULL WHERE approval_id IN (SELECT id FROM data_migration_approvals WHERE actor_id=$1)",
        [Ecto.UUID.dump!(name)]
      )

      Repo.query!("DELETE FROM spending_controls WHERE target='installation' AND limits ? $1", [
        name
      ])

      Repo.query!("DELETE FROM data_migration_definitions WHERE owner=$1", [name])
      Repo.query!("DELETE FROM data_migration_deployments WHERE environment=$1", [name])
    end)
  end
end
