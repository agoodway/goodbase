defmodule GoodBase.DataMigration.RecoveryTest do
  use GoodBase.DataCase, async: false
  alias GoodBase.DataMigration.{Context, PluginSource, Run, Runner, Store}
  alias GoodBase.Plugins.Deployment

  defp install(modules) do
    old = Application.fetch_env(:goodbase, :extra_data_migrations)

    on_exit(fn ->
      case old do
        {:ok, v} -> Application.put_env(:goodbase, :extra_data_migrations, v)
        :error -> Application.delete_env(:goodbase, :extra_data_migrations)
      end
    end)

    Application.put_env(
      :goodbase,
      :extra_data_migrations,
      for(m <- modules, do: {:test, {"test", m}})
    )

    plan = PluginSource.build!(Deployment.catalog!())

    intent = %{
      environment: "test",
      generation: 1,
      deployment_id: "one",
      digest: "sha256:" <> plan.digest,
      plugin_fingerprint: plan.digest,
      build_id: "one",
      plan_digest: plan.digest
    }

    {:ok, _} = Store.begin_deploy(intent)

    runs =
      for d <- plan.definitions do
        {:ok, r} = Store.ensure_run(d, intent)
        r
      end

    {intent, runs}
  end

  defmodule Batch do
    use GoodBase.DataMigration, owner: "test", version: 1, attempt_limit: 3
    @impl true
    def run_batch(_, cursor, _) do
      if Process.get(:fault) == :before, do: raise("before")
      Repo.query!("INSERT INTO results VALUES ($1)", [if(cursor, do: 1, else: 0)])

      case Process.get(:fault) do
        :after_write -> raise "after"
        :timeout -> exit(:timeout)
        :repeat -> {:continue, cursor, 1}
        _ when is_nil(cursor) -> {:continue, %{"account" => 1}, 1}
        _ -> {:done, 1}
      end
    end
  end

  defp due(r),
    do:
      Repo.query!(
        "UPDATE data_migration_runs SET next_retry_at=now()-interval '1 second' WHERE id=$1",
        [Ecto.UUID.dump!(r.id)]
      )

  for fault <- [:before, :after_write, :timeout, nil] do
    test "resumes with identical account output after #{inspect(fault)} and lost acknowledgement" do
      Repo.query!("CREATE TEMP TABLE results (n integer) ON COMMIT DROP")
      {_, [r]} = install([Batch])

      if unquote(fault) do
        Process.put(:fault, unquote(fault))
        assert {:ok, %Run{status: :retry}} = Runner.step(r.id, :job)
        Process.delete(:fault)
        due(r)
      end

      Runner.step(r.id, :job)
      assert {:ok, %Run{progress: 2, status: :completed}} = Runner.step(r.id, :job)
      assert [[0], [1]] == Repo.query!("SELECT n FROM results ORDER BY n").rows
    end
  end

  test "repeated cursor rolls back writes" do
    Repo.query!("CREATE TEMP TABLE results (n integer) ON COMMIT DROP")
    {_, [r]} = install([Batch])
    Runner.step(r.id, :job)
    Process.put(:fault, :repeat)
    assert {:ok, %Run{status: :failed}} = Runner.step(r.id, :job)
    assert [[0]] == Repo.query!("SELECT n FROM results").rows
  end

  defmodule Remote do
    use GoodBase.DataMigration, owner: "test", version: 2, mode: :external, delivery: :lookup
    @impl true
    def confirmed_checkpoint(_, _), do: {:continue, 1, 1}
    @impl true
    def prepare_effect(_, nil), do: Process.get(:preparation, {:ready, "key"})
    def prepare_effect(_, _), do: :done
    @impl true
    def send_effect(_, id) do
      send(Process.get(:provider, self()), {:sent, id, Repo.in_transaction?()})
      if Process.get(:provider), do: Process.exit(self(), :kill)
      exit(:lost_ack)
    end

    @impl true
    def lookup_effect(_, id) do
      send(self(), {:lookup, id})
      Process.get(:lookup, {:park, :unknown})
    end
  end

  test "lost acknowledgement reconciles without replay" do
    {_, [r]} = install([Remote])
    assert {:ok, %{status: :retry}} = Runner.step(r.id, :job)
    assert_received {:sent, id, false}
    due(r)
    Process.put(:preparation, :done)
    Process.put(:lookup, {:confirmed, 1, 1})
    assert {:ok, %{progress: 1}} = Runner.step(r.id, :job)
    assert_received {:lookup, ^id}
    assert {:ok, %{status: :completed}} = Runner.step(r.id, :job)
    refute_received {:sent, _, _}
  end

  test "unknown delivery parks and blocks retries" do
    {_, [r]} = install([Remote])
    Runner.step(r.id, :job)
    due(r)
    assert {:ok, %{status: :needs_review}} = Runner.step(r.id, :job)
    assert {:error, :needs_review} = Runner.step(r.id, :job)
  end

  test "proven non-delivery retries with the same durable ID" do
    {_, [r]} = install([Remote])
    Runner.step(r.id, :job)
    assert_received {:sent, id, false}
    due(r)
    Process.put(:lookup, :not_sent)
    assert {:ok, %{status: :retry}} = Runner.step(r.id, :job)
    assert_received {:lookup, ^id}
    due(r)
    Runner.step(r.id, :job)
    assert_received {:sent, ^id, false}
  end

  test "absence at lookup cannot authorize a second send while an expired sender could resume" do
    {_, [r]} = install([Remote])
    {:ok, c} = Store.claim(r.id, :old)
    {:ok, e} = Store.prepare_effect(c, "key")
    {:ok, _} = Store.mark_sending(c, e.id)

    Repo.query!(
      "UPDATE data_migration_runs SET lease_expires_at=now()-interval '1 second' WHERE id=$1",
      [Ecto.UUID.dump!(r.id)]
    )

    Process.put(:lookup, :not_sent)
    assert {:ok, %{status: :needs_review}} = Runner.step(r.id, :job)
    refute_received {:sent, _, _}
  end

  test "reconciliation transactions renew a current lease without changing its token" do
    {_, [r]} = install([Batch])
    {:ok, c} = Store.claim(r.id, :current)

    Repo.query!(
      "UPDATE data_migration_runs SET lease_expires_at=clock_timestamp()+interval '5 seconds' WHERE id=$1",
      [Ecto.UUID.dump!(r.id)]
    )

    ctx =
      struct!(Context,
        run: r,
        claim: c,
        definition: Batch.__data_migration__(),
        intent: %{}
      )

    {:ok, _} = Context.with_claim(ctx, fn run -> {:ok, run} end)
    fresh = Repo.reload!(r)
    assert fresh.token == c.token
    assert DateTime.diff(fresh.lease_expires_at, DateTime.utc_now()) > 45
  end

  test "pause stops the next batch and transient failures are capped" do
    Repo.query!("CREATE TEMP TABLE results (n integer) ON COMMIT DROP")
    {_, [r]} = install([Batch])
    {:ok, first} = Runner.step(r.id, :job)
    actor = Ecto.UUID.generate()
    {:ok, paused} = Store.transition(r.id, first.revision, :pause, actor)
    assert {:error, :paused} = Runner.step(r.id, :job)
    {:ok, _} = Store.transition(r.id, paused.revision, :resume, actor)
    Process.put(:fault, :timeout)

    for n <- 1..2 do
      assert {:ok, %{status: :retry, attempts: ^n}} = Runner.step(r.id, :job)
      assert {:error, :busy} = Runner.step(r.id, :job)
      due(r)
    end

    assert {:ok, %{status: :failed, attempts: 3, progress: 1}} = Runner.step(r.id, :job)
    assert [[0]] == Repo.query!("SELECT n FROM results").rows
  end

  test "a killed sender leaves a takeover lookup and never a second dispatch" do
    {_, [r]} = install([Remote])
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:provider, parent)
        Runner.step(r.id, :job)
      end)

    assert_receive {:sent, id, false}, 2000
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert Repo.reload!(r).status == :running

    Repo.query!(
      "UPDATE data_migration_runs SET lease_expires_at=now()-interval '1 second' WHERE id=$1",
      [Ecto.UUID.dump!(r.id)]
    )

    Process.put(:lookup, {:confirmed, 1, 1})
    assert {:ok, %{progress: 1}} = Runner.step(r.id, :job)
    assert_received {:lookup, ^id}
    refute_received {:sent, _, _}
  end

  defmodule IdempotentRemote do
    use GoodBase.DataMigration,
      owner: "test",
      version: 3,
      mode: :external,
      delivery: :idempotent,
      attempt_limit: 2

    @impl true
    def confirmed_checkpoint(_, _), do: {:continue, 1, 1}
    @impl true
    def prepare_effect(_, nil), do: {:ready, "idem-key"}
    def prepare_effect(_, _), do: :done

    @impl true
    def send_effect(_, id) do
      send(self(), {:sent, id})
      Process.get(:send_result, {:retry, :transient})
    end

    @impl true
    def lookup_effect(_, id) do
      send(self(), {:lookup, id})
      Process.get(:lookup, :not_sent)
    end
  end

  test "external attempt exhaustion while sending parks effect as needs_review" do
    {_, [r]} = install([IdempotentRemote])
    Process.put(:send_result, {:retry, :transient})
    Process.put(:lookup, {:retry, :transient})
    assert {:ok, %{status: :retry, attempts: 1}} = Runner.step(r.id, :job)
    assert_received {:sent, id}
    due(r)
    assert {:ok, %{status: :needs_review}} = Runner.step(r.id, :job)
    assert_received {:lookup, ^id}

    assert [["needs_review"]] ==
             Repo.query!("SELECT state FROM data_migration_effects WHERE id=$1", [id]).rows
  end

  test "idempotent external delivery retries with same durable ID after sender crash without sender_returned" do
    {_, [r]} = install([IdempotentRemote])
    {:ok, c} = Store.claim(r.id, :crashed_worker)
    {:ok, e} = Store.prepare_effect(c, "idem-key")
    {:ok, _} = Store.mark_sending(c, e.id)

    Repo.query!(
      "UPDATE data_migration_runs SET lease_expires_at=now()-interval '1 second' WHERE id=$1",
      [Ecto.UUID.dump!(r.id)]
    )

    Process.put(:lookup, :not_sent)
    assert {:ok, %{status: :retry}} = Runner.step(r.id, :job)
    assert_received {:lookup, id}
    assert id == e.id
    due(r)
    Process.put(:send_result, {:confirmed, 1, 1})
    assert {:ok, %{status: :pending, progress: 1}} = Runner.step(r.id, :job)
    assert_received {:sent, ^id}
  end
end
