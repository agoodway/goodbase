defmodule GoodBase.DataMigration.OperationsTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures

  alias GoodBase.DataMigration.{
    Approval,
    Definition,
    Notifications,
    Operations,
    PluginSource,
    Run,
    Runner,
    Store
  }

  alias GoodBase.Plugins.Deployment
  alias GoodBase.TestEnv

  defmodule Manual do
    use GoodBase.DataMigration, owner: "ops", version: 1, trigger: :manual

    def approval_inputs(_),
      do:
        {:ok,
         %{
           financial: true,
           input_digest: Definition.digest(Process.get(:mapping, 1)),
           fence_revision: 4,
           journal_watermark: "42",
           summary: "One mapping"
         }}

    def approval_granted(_, a) do
      Process.put(:approved, a.revision)
      :ok
    end

    def approval_revoked(_, _), do: :ok
    @impl true
    def run_batch(_, nil, _), do: {:continue, "private", 1}
    def run_batch(_, _, _), do: {:done, 0}
  end

  defmodule Delivery do
    use GoodBase.DataMigration, owner: "delivery", version: 1, mode: :external, delivery: :lookup
    @impl true
    def prepare_effect(_, nil), do: {:ready, "item"}
    def prepare_effect(_, "next"), do: :done
    @impl true
    def send_effect(_, _), do: {:park, :unknown}
    @impl true
    def lookup_effect(_, _), do: {:park, :unknown}
    @impl true
    def confirmed_checkpoint(_, _), do: {:continue, "next", 1}
  end

  defmodule Cleanup do
    use GoodBase.DataMigration,
      owner: "ops",
      version: 2,
      phase: :cleanup,
      dependencies: [{"ops", 1}]

    @impl true
    def run_batch(_, _, _), do: {:done, 0}
  end

  setup do
    TestEnv.put_env_on_exit(:goodbase, :extra_data_migrations,
      delivery: {"delivery", Delivery},
      manual: {"ops", Manual},
      cleanup: {"ops", Cleanup}
    )

    plan = PluginSource.build!(Deployment.catalog!())

    intent = %{
      environment: "ops",
      generation: 1,
      deployment_id: "release",
      digest: "sha256:" <> plan.digest,
      plugin_fingerprint: plan.digest,
      build_id: "one",
      plan_digest: plan.digest
    }

    {:ok, _} = Store.begin_deploy(intent)

    [r, c] =
      for d <- plan.definitions, d.owner == "ops" do
        {:ok, r} = Store.ensure_run(d, intent)
        r
      end

    %{s: user_scope_fixture(superadmin_fixture()), r: r, c: c}
  end

  test "a superseded execution permits audited retirement only", %{s: s, r: r} do
    current = GoodBase.DataMigration.Deployment.current("ops")
    {:ok, _} = Store.begin_deploy(%{current | generation: 2, deployment_id: "next"})
    assert {:error, :stale_deployment} = Operations.command(s, r.id, r.revision, :pause)

    assert {:ok, %{status: :retired}} =
             Operations.command(s, r.id, r.revision, {:retire, "ticket"})
  end

  test "an abandoned running lease can be retired only after supersession", %{s: s, r: r} do
    {:ok, claim} = Store.claim(r.id, :job)
    revision = claim.run.revision
    assert {:error, _} = Operations.command(s, r.id, revision, {:retire, "ticket"})
    current = GoodBase.DataMigration.Deployment.current("ops")
    {:ok, _} = Store.begin_deploy(%{current | generation: 2, deployment_id: "next"})
    assert {:ok, %{actions: [:retire]}} = Operations.get(s, r.id)
    assert {:ok, %{status: :retired}} = Operations.command(s, r.id, revision, {:retire, "ticket"})
    assert {:error, _} = Store.checkpoint(claim, {:done, 1})
  end

  test "a confirmed external delivery advances the checkpoint without replay", %{s: s} do
    current = GoodBase.DataMigration.Deployment.current("ops")
    {:ok, r} = Store.ensure_run(Delivery.__data_migration__(), current)
    {:ok, %{status: :needs_review}} = Runner.step(r.id, :job)
    {:ok, row} = Operations.get(s, r.id)

    sources = Application.fetch_env!(:goodbase, :extra_data_migrations)
    TestEnv.put_env_on_exit(:goodbase, :extra_data_migrations, [])

    assert {:error, :invalid_checkpoint} =
             Operations.command(
               s,
               r.id,
               row.revision,
               {:resolve, row.effect.id, :confirmed, "receipt"}
             )

    Application.put_env(:goodbase, :extra_data_migrations, sources)

    assert {:ok, %{progress: 1}} =
             Operations.command(
               s,
               r.id,
               row.revision,
               {:resolve, row.effect.id, :confirmed, "receipt"}
             )

    assert {:ok, %{status: :completed, progress: 1}} = Runner.step(r.id, :job)
  end

  test "display a safe explanation for a known failure", %{s: s, r: r} do
    {:ok, claim} = Store.claim(r.id, :job)
    {:ok, _} = Store.checkpoint(claim, {:error, :drift})
    assert {:ok, %{diagnostic: "Journal verification failed."}} = Operations.get(s, r.id)
  end

  test "only current human admins may read or mutate", %{s: s, r: r} do
    for scope <- [
          user_scope_fixture(),
          %{s | impersonator: %{}},
          %{s | service_account: %{}},
          %{s | execution: %{}},
          %{s | admin_api_key: %{}}
        ] do
      assert {:error, :forbidden} = Operations.command(scope, r.id, r.revision, :pause)
      assert {:error, :forbidden} = Operations.list(scope, %{}, 1)
    end

    Repo.update!(change(s.user, superadmin: false))
    assert {:error, :forbidden} = Operations.command(s, r.id, r.revision, :pause)
    other = superadmin_fixture()
    Repo.delete!(other)

    assert {:error, :forbidden} =
             Operations.command(user_scope_fixture(other), r.id, r.revision, :pause)
  end

  test "CAS, attribution and redaction preserve committed cursor on retry", %{s: s, r: r} do
    {:ok, claim} = Store.claim(r.id, :job)
    {:ok, _} = Store.checkpoint(claim, {:continue, "private", 1})
    {:ok, claim} = Store.claim(r.id, :job)
    {:ok, f} = Store.checkpoint(claim, {:error, :private_error})
    assert {:ok, [row]} = Operations.list(s, %{status: :failed}, 1)
    assert row.release == "release"
    refute inspect(row) =~ "private"
    assert {:ok, x} = Operations.command(s, r.id, f.revision, :retry)
    assert Run.cursor(Repo.get!(Run, r.id)) == "private"
    assert {:error, :stale_revision} = Operations.command(s, r.id, f.revision, :retry)
    assert {:ok, y} = Operations.command(s, r.id, x.revision, :pause)
    assert {:ok, z} = Operations.command(s, r.id, y.revision, :resume)
    assert hd(z.history).actor_id == s.user.id
    refute inspect(z) =~ "private"
  end

  test "manual approval binds reviewed inputs across checkpoints, revocation prevents replay", %{
    s: s,
    r: r
  } do
    {:ok, row} = Operations.get(s, r.id)
    assert {:ok, a} = Approval.authorize(s, r, :manual, row.review)
    assert a.actor_id == s.user.id and a.fence_revision == 4 and a.journal_watermark == "42"
    assert Process.get(:approved) == a.revision

    assert [[true]] =
             Repo.query!("SELECT dispatch_job IS NOT NULL FROM data_migration_runs WHERE id=$1", [
               Ecto.UUID.dump!(r.id)
             ]).rows

    assert {:ok, _next} = Runner.step(r.id, :job)
    Process.put(:mapping, 2)
    assert {:ok, %{status: :failed, error_code: "ineligible"} = failed} = Runner.step(r.id, :job)
    assert {:ok, revoked} = Operations.command(s, r.id, failed.revision, :revoke)
    Process.delete(:mapping)
    assert {:error, :failed} = Runner.step(r.id, :job)
    assert {:error, :stale_revision} = Approval.authorize(s, r, :manual, row.review)
    assert {:ok, _} = Operations.command(s, r.id, revoked.revision, {:approve, row.review})
    assert {:ok, %{status: :completed}} = Runner.step(r.id, :job)
  end

  test "expired approval cannot run", %{s: s, r: r} do
    {:ok, row} = Operations.get(s, r.id)
    {:ok, a} = Approval.authorize(s, r, :manual, row.review)
    {:ok, _} = Operations.command(s, r.id, a.revision, :revoke)
    now = DateTime.utc_now()

    Repo.insert!(%{
      a
      | id: nil,
        revision: a.revision + 1,
        approved_at: DateTime.add(now, -20),
        expires_at: DateTime.add(now, -10)
    })

    assert {:error, :approval_required} = Runner.step(r.id, :job)
  end

  test "cleanup needs dependency proof and distinct confirmation", %{s: s, r: r, c: c} do
    {:ok, row} = Operations.get(s, c.id)

    assert {:error, :dependency_blocked} =
             Approval.authorize(s, c, :cleanup, Map.put(row.review, :confirm_cleanup, true))

    {:ok, claim} = Store.claim(r.id, :job)
    {:ok, _} = Store.checkpoint(claim, {:done, 0})
    assert {:error, :confirmation_required} = Approval.authorize(s, c, :cleanup, row.review)

    assert {:ok, _} =
             Approval.authorize(s, c, :cleanup, Map.put(row.review, :confirm_cleanup, true))

    assert {:ok, %{status: :completed}} = Runner.step(c.id, :job)
  end

  test "parked effects require evidence before audited retirement", %{s: s, r: r} do
    {:ok, claim} = Store.claim(r.id, :job)
    {:ok, e} = Store.prepare_effect(claim, "private")
    {:ok, _} = Store.mark_sending(claim, e.id)
    {:ok, p} = Store.park_effect(claim, e.id, :private)
    {:ok, row} = Operations.get(s, r.id)
    refute inspect(row) =~ "private"
    assert row.effect.id == e.id
    assert {:error, _} = Operations.command(s, r.id, p.revision, {:retire, "ticket"})

    assert {:error, _} =
             Operations.command(s, r.id, p.revision, {:resolve, e.id, :confirmed, " "})

    assert {:ok, next} =
             Operations.command(
               s,
               r.id,
               p.revision,
               {:resolve, e.id, :confirmed, "private evidence"}
             )

    assert {:ok, last} = Operations.command(s, r.id, next.revision, {:retire, "private ticket"})
    assert last.status == :retired
    assert hd(last.history).actor_id == s.user.id
    refute inspect(last) =~ "private"
  end

  test "delivery failure retries only the terminal alert", %{s: s, r: r} do
    {:ok, claim} = Store.claim(r.id, :job)
    {:ok, f} = Store.checkpoint(claim, {:error, :private})
    TestEnv.put_env_on_exit(:goodbase, :extra_notification_sources, [])
    assert {:error, :delivery_failed} = Notifications.sweep()

    TestEnv.merge_keyword_env(:goodbase, :extra_notification_sources,
      data_migrations: Notifications
    )

    assert {:ok, 1} = Notifications.sweep()
    assert {:ok, 0} = Notifications.sweep()
    assert Repo.get!(Run, r.id).revision == f.revision
    {:ok, row} = Operations.get(s, r.id)
    {:ok, _} = Operations.command(s, r.id, row.revision, {:approve, row.review})
    assert {:ok, 0} = Notifications.sweep()
  end

  test "proven non-delivery reuses the effect and permits retirement before dispatch", %{
    s: s,
    r: r
  } do
    {:ok, claim} = Store.claim(r.id, :job)
    {:ok, e} = Store.prepare_effect(claim, "private")
    {:ok, _} = Store.mark_sending(claim, e.id)
    {:ok, p} = Store.park_effect(claim, e.id, :private)

    assert {:error, :effect_conflict} =
             Operations.command(s, r.id, p.revision, {:resolve, "other", :not_sent, "ticket"})

    assert {:ok, next} =
             Operations.command(s, r.id, p.revision, {:resolve, e.id, :not_sent, "ticket"})

    assert next.effect.id == e.id and next.effect.state == "prepared"

    assert {:ok, %{status: :retired}} =
             Operations.command(s, r.id, next.revision, {:retire, "ticket"})
  end

  test "operator effect resolution resets retry attempts for confirmed and not_sent", %{
    s: s,
    r: r
  } do
    Repo.update!(Ecto.Changeset.change(r, attempts: 4))
    {:ok, c} = Store.claim(r.id, :job)
    {:ok, e} = Store.prepare_effect(c, "reset-key")
    {:ok, _} = Store.mark_sending(c, e.id)
    {:ok, parked} = Store.park_effect(c, e.id, :unknown)
    assert parked.attempts == 4

    assert {:ok, %{status: :pending, attempts: 0} = after_not_sent} =
             Operations.command(s, r.id, parked.revision, {:resolve, e.id, :not_sent, "inc-1"})

    {:ok, c2} = Store.claim(r.id, :job)
    {:ok, _} = Store.mark_sending(c2, e.id)
    Repo.update!(Ecto.Changeset.change(Repo.get!(Run, r.id), attempts: 4))
    {:ok, parked2} = Store.park_effect(c2, e.id, :unknown)
    assert after_not_sent.revision < parked2.revision

    assert {:ok, %{status: :paused, attempts: 0}} =
             Operations.command(
               s,
               r.id,
               parked2.revision,
               {:resolve, e.id, :confirmed, "inc-2"}
             )
  end
end
