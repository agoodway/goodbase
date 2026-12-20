defmodule GoodBase.DataMigration.OwnershipTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.DataMigration.Store
  alias GoodBase.Repo

  setup do
    name = Ecto.UUID.generate()
    hash = String.duplicate("a", 64)

    intent = %{
      environment: name,
      generation: 1,
      deployment_id: name,
      digest: "sha256:" <> hash,
      plugin_fingerprint: hash,
      build_id: name,
      plan_digest: hash
    }

    on_exit(fn ->
      db(fn ->
        Repo.query!("DELETE FROM data_migration_definitions WHERE owner=$1", [name])
        Repo.query!("DELETE FROM data_migration_deployments WHERE environment=$1", [name])
      end)
    end)

    db(fn ->
      {:ok, _} = Store.begin_deploy(intent)

      {:ok, r} =
        Store.ensure_run(
          %{owner: name, version: 1, checksum: hash, policy: :once, phase: :background},
          intent
        )

      %{run: r}
    end)
  end

  test "one winner, expired worker cannot commit", %{run: r} do
    assert [error: :busy, ok: old] = race(fn -> Store.claim(r.id, "worker") end)

    db(fn ->
      expire(r)
      assert {:error, :stale_claim} = Store.checkpoint(old, {:done, 1})
      {:ok, new} = Store.claim(r.id, "replacement")
      assert new.token > old.token
      assert {:error, :stale_claim} = Store.checkpoint(old, {:done, 1})
      assert {:ok, %{progress: 2}} = Store.checkpoint(new, {:done, 2})
    end)
  end

  test "pause and claim serialize", %{run: r} do
    assert [error: reason, ok: _] =
             race(fn -> Store.claim(r.id, "worker") end, fn ->
               Store.transition(r.id, r.revision, :pause, Ecto.UUID.generate())
             end)

    assert reason in [:paused, :stale_revision]
  end

  test "sending is exclusive and recovery preserves ambiguous evidence", %{run: r} do
    {claim, effect} =
      db(fn ->
        {:ok, c} = Store.claim(r.id, "worker")
        {:ok, e} = Store.prepare_effect(c, "stable")
        {c, e}
      end)

    assert [error: :effect_conflict, ok: _] = race(fn -> Store.mark_sending(claim, effect.id) end)

    db(fn ->
      expire(r)
      {:ok, c} = Store.claim(r.id, "replacement")
      assert {:ok, %{state: :sending, id: id, attempt: 1}} = Store.prepare_effect(c, "stable")
      assert id == effect.id
      assert {:error, :effect_conflict} = Store.mark_sending(c, id)
      assert {:error, :stale_claim} = Store.confirm_effect(claim, id, :confirmed)
      assert {:ok, %{status: :needs_review}} = Store.park_effect(c, id, "sensitive message")
      assert {:error, :needs_review} = Store.claim(r.id, "worker")
    end)
  end

  test "confirmed effect and checkpoint roll back together", %{run: r} do
    db(fn ->
      {:ok, c} = Store.claim(r.id, "worker")
      {:ok, e} = Store.prepare_effect(c, "stable")
      {:ok, _} = Store.mark_sending(c, e.id)

      assert {:error, :crash} =
               Repo.transact(fn ->
                 {:ok, _} = Store.confirm_effect(c, e.id, :confirmed)
                 {:ok, _} = Store.checkpoint(c, {:done, 1})
                 {:error, :crash}
               end)

      assert {:ok, %{state: :sending}} = Store.prepare_effect(c, "stable")
    end)
  end

  test "a send blocks progress until resolved and only proven non-delivery allows reuse", %{
    run: r
  } do
    db(fn ->
      {:ok, c} = Store.claim(r.id, "worker")
      {:ok, e} = Store.prepare_effect(c, "stable")
      {:ok, _} = Store.mark_sending(c, e.id)
      assert {:error, :unresolved_effect} = Store.checkpoint(c, {:done, 1})
      assert {:error, :effect_conflict} = Store.prepare_effect(c, "another")
      assert {:ok, %{state: :prepared}} = Store.confirm_effect(c, e.id, :not_sent)
      assert {:ok, %{attempt: 2}} = Store.mark_sending(c, e.id)

      assert {:ok, %{status: :completed}} =
               Store.with_claim(c, fn _ ->
                 {:ok, _} = Store.confirm_effect(c, e.id, :confirmed)
                 Store.checkpoint(c, {:done, 1})
               end)
    end)
  end

  defp expire(r),
    do:
      Repo.query!(
        "UPDATE data_migration_runs SET lease_expires_at=now()-interval '1 minute' WHERE id=$1",
        [Ecto.UUID.dump!(r.id)]
      )

  defp db(fun), do: Sandbox.unboxed_run(Repo, fun)
  defp race(fun), do: race(fun, fun)

  defp compete(parent, fun), do: db(fn -> await_start(parent, fun) end)

  defp await_start(parent, fun) do
    send(parent, {:ready, self()})

    receive do
      :go -> fun.()
    end
  end

  defp race(a, b) do
    parent = self()

    tasks = for fun <- [a, b], do: Task.async(fn -> compete(parent, fun) end)

    for t <- tasks do
      pid = t.pid
      assert_receive {:ready, ^pid}, 3000
    end

    for t <- tasks, do: send(t.pid, :go)
    Enum.sort(Task.await_many(tasks))
  end
end
