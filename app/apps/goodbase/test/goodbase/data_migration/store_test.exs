defmodule GoodBase.DataMigration.StoreTest do
  use GoodBase.DataCase, async: true
  alias GoodBase.DataMigration.{Event, Run, Store}

  @hash String.duplicate("a", 64)
  @intent %{
    environment: "test",
    generation: 1,
    deployment_id: "first",
    digest: "sha256:" <> @hash,
    plugin_fingerprint: @hash,
    build_id: "build-1",
    plan_digest: @hash
  }
  @next %{@intent | generation: 2, deployment_id: "second"}
  @definition %{owner: "core", version: 1, checksum: @hash, policy: :once, phase: :background}

  test "requires complete immutable deployment identity and orders retries" do
    for field <- Map.keys(@intent) do
      assert {:error, :invalid_intent} = Store.begin_deploy(Map.delete(@intent, field))
    end

    assert {:error, :invalid_intent} = Store.begin_deploy(%{@intent | digest: "latest"})
    assert {:ok, first} = Store.begin_deploy(@intent)
    assert {:ok, ^first} = Store.begin_deploy(@intent)

    for field <- [:digest, :build_id, :plugin_fingerprint, :plan_digest, :deployment_id] do
      assert {:error, :deployment_conflict} =
               Store.begin_deploy(
                 Map.put(@intent, field, String.replace(Map.fetch!(@intent, field), ~r/.$/, "b"))
               )
    end

    assert {:error, :deployment_conflict} =
             Store.begin_deploy(%{
               @next
               | deployment_id: "first",
                 digest: "sha256:" <> String.duplicate("b", 64)
             })

    assert {:ok, _} = Store.begin_deploy(@next)
    assert {:error, :stale_deployment} = Store.begin_deploy(@intent)
  end

  test "an unconfirmed send keeps its original generation available for recovery" do
    {:ok, _} = Store.begin_deploy(@intent)
    {:ok, run} = Store.ensure_run(%{@definition | policy: :per_release}, @intent)
    {:ok, claim} = Store.claim(run.id, "worker")
    {:ok, effect} = Store.prepare_effect(claim, "key")
    {:ok, _} = Store.mark_sending(claim, effect.id)
    assert {:error, :unresolved_effect} = Store.begin_deploy(@next)
    assert {:ok, _} = Store.begin_deploy(@intent)
    assert {:ok, _} = Store.confirm_effect(claim, effect.id, :confirmed)
    assert {:ok, _} = Store.checkpoint(claim, {:done, 1})
    assert {:ok, _} = Store.begin_deploy(@next)
  end

  test "once survives rollout, per release repeats, changed definitions need new versions" do
    {:ok, _} = Store.begin_deploy(@intent)
    release = %{@definition | version: 2, policy: :per_release}
    {:ok, a} = Store.ensure_run(@definition, @intent)
    {:ok, b} = Store.ensure_run(release, @intent)

    assert {:error, :checksum_drift} =
             Store.ensure_run(%{@definition | checksum: String.duplicate("b", 64)}, @intent)

    {:ok, _} = Store.begin_deploy(@next)
    {:ok, c} = Store.ensure_run(@definition, @next)
    {:ok, d} = Store.ensure_run(release, @next)
    assert a.id == c.id
    refute b.id == d.id

    assert {:ok, _} =
             Store.ensure_run(%{release | checksum: String.duplicate("c", 64)}, @next)
  end

  test "on change counts reversions but skips identical retries" do
    {:ok, _} = Store.begin_deploy(@intent)

    runs =
      for digest <- ["a", "a", "b", "a"] do
        {:ok, run} =
          Store.ensure_run(
            Map.merge(@definition, %{
              policy: :on_change,
              desired_digest: String.duplicate(digest, 64)
            }),
            @intent
          )

        run
      end

    assert Enum.map(runs, & &1.desired_revision) == [1, 1, 2, 3]
    assert length(Enum.uniq_by(runs, & &1.id)) == 3
  end

  test "new generation fences late admission, claims and checkpoints even after rebinding" do
    {:ok, _} = Store.begin_deploy(@intent)
    {:ok, r} = Store.ensure_run(@definition, @intent)
    {:ok, old} = Store.claim(r.id, "worker")
    {:ok, _} = Store.begin_deploy(@next)
    assert {:error, :stale_deployment} = Store.ensure_run(@definition, @intent)
    assert {:error, :stale_deployment} = Store.claim(r.id, "worker")
    assert {:error, :stale_deployment} = Store.checkpoint(old, {:done, 1})
    {:ok, _} = Store.ensure_run(@definition, @next)
    assert {:error, :stale_deployment} = Store.claim(r.id, "worker", @intent)
    {:ok, new} = Store.claim(r.id, "worker", @next)
    assert {:error, :stale_claim} = Store.checkpoint(old, {:done, 1})
    assert {:error, :stale_claim} = Store.checkpoint(%{new | generation: 1}, {:done, 1})
    assert {:ok, %{status: :completed, progress: 1}} = Store.checkpoint(new, {:done, 1})
  end

  test "pause is revision guarded, events retain only safe details" do
    {:ok, _} = Store.begin_deploy(@intent)
    {:ok, r} = Store.ensure_run(@definition, @intent)
    actor = Ecto.UUID.generate()
    {:ok, p} = Store.transition(r.id, r.revision, :pause, actor)
    assert {:error, :paused} = Store.claim(r.id, "worker")
    assert {:error, :stale_revision} = Store.transition(r.id, r.revision, :resume, actor)
    {:ok, _} = Store.transition(r.id, p.revision, :resume, actor)
    {:ok, c} = Store.claim(r.id, "worker")
    {:ok, r} = Store.checkpoint(c, {:continue, 42, 3})
    assert Run.cursor(r) == 42
    {:ok, c} = Store.claim(r.id, "worker")
    {:ok, f} = Store.checkpoint(c, {:error, "private customer payload"})
    assert f.progress == 3
    assert f.error_code == "migration_error"
    events = Repo.all(from e in Event, where: e.run_id == ^r.id, order_by: e.revision)
    assert Enum.map(events, & &1.revision) == Enum.to_list(1..f.revision)
    assert Enum.at(events, 1).actor_id == actor

    assert_raise Postgrex.Error, fn ->
      Repo.query!("DELETE FROM data_migration_events WHERE run_id=$1", [Ecto.UUID.dump!(r.id)],
        mode: :savepoint
      )
    end
  end

  test "retry uses database time and operator retry keeps the last committed cursor" do
    {:ok, _} = Store.begin_deploy(@intent)
    {:ok, r} = Store.ensure_run(@definition, @intent)
    {:ok, c} = Store.claim(r.id, "worker")
    {:ok, _} = Store.checkpoint(c, {:continue, %{"last" => 7}, 7})
    {:ok, c} = Store.claim(r.id, "worker")
    {:ok, retry} = Store.checkpoint(c, {:retry, :provider_unavailable, 300})
    assert retry.attempts == 1
    assert retry.error_code == "provider_unavailable"
    assert DateTime.diff(retry.next_retry_at, retry.updated_at) in 299..300
    assert {:error, :busy} = Store.claim(r.id, "worker")
    {:ok, _} = Store.transition(r.id, retry.revision, :retry, Ecto.UUID.generate())
    {:ok, c} = Store.claim(r.id, "worker")
    assert Run.cursor(c.run) == %{"last" => 7}
    assert c.run.attempts == 0

    assert {:ok, %{progress: 7, error_code: "migration_error"}} =
             Store.checkpoint(c, {:error, :"unstructured private data"})
  end

  test "approval revisions preserve financial bindings independently of checkpoints" do
    {:ok, _} = Store.begin_deploy(@intent)
    {:ok, r} = Store.ensure_run(@definition, @intent)

    attrs = %{
      run_id: Ecto.UUID.dump!(r.id),
      revision: 1,
      action: "approve",
      actor_id: Ecto.UUID.bingenerate(),
      input_digest: @hash,
      financial: true,
      expires_at: DateTime.add(DateTime.utc_now(), 300)
    }

    assert_raise Postgrex.Error, fn ->
      Repo.insert_all("data_migration_approvals", [attrs], mode: :savepoint)
    end

    assert {1, _} =
             Repo.insert_all("data_migration_approvals", [
               Map.merge(attrs, %{fence_revision: 1, journal_watermark: "journal-1"})
             ])

    {:ok, c} = Store.claim(r.id, "worker")
    {:ok, _} = Store.checkpoint(c, {:continue, 1, 1})

    assert_raise Postgrex.Error, fn ->
      Repo.query!(
        "UPDATE data_migration_approvals SET revision=2 WHERE run_id=$1",
        [attrs.run_id],
        mode: :savepoint
      )
    end

    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE data_migration_approvals SET revoked_at=clock_timestamp() WHERE run_id=$1 AND revision=1",
               [attrs.run_id]
             )

    assert_raise Postgrex.Error, fn ->
      Repo.query!(
        "UPDATE data_migration_approvals SET revoked_at=NULL WHERE run_id=$1",
        [attrs.run_id],
        mode: :savepoint
      )
    end
  end
end
