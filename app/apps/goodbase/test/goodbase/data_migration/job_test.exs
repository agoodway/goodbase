defmodule GoodBase.DataMigration.JobTest do
  use GoodBase.DataCase, async: false
  alias GoodBase.DataMigration.{Dispatcher, Job, PluginSource, Runner, Store}
  alias GoodBase.Plugins.Deployment
  alias GoodBase.TestEnv

  defmodule Batch do
    use GoodBase.DataMigration, owner: "test", version: 1
    @impl true
    def run_batch(_, nil, _) do
      if Process.get(:retry), do: {:retry, :timeout}, else: {:continue, 1, 1}
    end

    def run_batch(_, 1, _), do: {:done, 1}
  end

  defmodule Manual do
    use GoodBase.DataMigration, owner: "test", version: 2, trigger: :manual
    @impl true
    def run_batch(_, _, _), do: {:done, 1}
  end

  setup do
    TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: Repo, jobs: [Job])
    TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new([{:goodbase, :pgflow}]))
    TestEnv.put_env_on_exit(:goodbase, Dispatcher, delay_seconds: 3)
    :ok
  end

  defp install(module \\ Batch) do
    TestEnv.put_env_on_exit(:goodbase, :extra_data_migrations, test: {"test", module})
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
    {:ok, r} = Store.ensure_run(Enum.find(plan.definitions, &(&1.module == module)), intent)
    r
  end

  defp jobs do
    Repo.query!(
      "SELECT run_id::text,input FROM pgflow.runs WHERE flow_slug='data_migration' ORDER BY started_at"
    ).rows
  end

  defp deliver([id, input]), do: Job.perform(input, %{run_id: id})

  test "one batch per delivery, duplicate acknowledgement and delay" do
    r = install()
    assert {:ok, 1} = Dispatcher.sweep()
    assert {:ok, 0} = Dispatcher.sweep()
    [job] = jobs()
    assert List.last(job) == %{"run_id" => r.id}
    deliver(job)
    deliver(job)
    assert Repo.reload!(r).progress == 1

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM pgmq.q_data_migration WHERE vt > clock_timestamp()"
             ).rows

    assert length(jobs()) == 2
  end

  test "cron recovery honors the delay after a lost checkpoint acknowledgement" do
    r = install()
    assert {:ok, %{progress: 1}} = Runner.step(r.id, :job)
    Job.perform(%{}, %{})

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM pgmq.q_data_migration WHERE vt > clock_timestamp()"
             ).rows
  end

  test "a lost delivery expires and its replacement supersedes the original" do
    r = install()
    assert {:ok, 1} = Dispatcher.sweep()
    [lost] = jobs()

    Repo.query!("UPDATE data_migration_runs SET dispatch_until=clock_timestamp() WHERE id=$1", [
      Ecto.UUID.dump!(r.id)
    ])

    assert {:ok, 1} = Dispatcher.sweep()
    deliver(lost)
    assert Repo.reload!(r).token == 0
    [replacement] = jobs() -- [lost]
    deliver(replacement)
    assert Repo.reload!(r).progress == 1
  end

  test "ledger owns retry count and delayed delivery" do
    r = install()
    Dispatcher.sweep()
    Process.put(:retry, true)
    deliver(hd(jobs()))
    assert %{attempts: 1, status: :retry} = Repo.reload!(r)

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM pgmq.q_data_migration WHERE vt > clock_timestamp()"
             ).rows

    assert length(jobs()) == 2

    assert [[1, 1]] =
             Repo.query!(
               "SELECT f.opt_max_attempts,s.opt_max_attempts FROM pgflow.flows f JOIN pgflow.steps s USING(flow_slug) WHERE flow_slug='data_migration'"
             ).rows
  end

  test "paused and disabled workloads stay pending without timer or queue churn" do
    r = install()
    Application.put_env(:goodbase, :selected_workloads, MapSet.new())
    assert [] = Dispatcher.children()
    assert :disabled = Dispatcher.sweep()
    assert Repo.reload!(r).status == :pending
    Application.put_env(:goodbase, :selected_workloads, MapSet.new([{:goodbase, :pgflow}]))
    Dispatcher.sweep()
    {:ok, _} = Store.transition(r.id, r.revision, :pause, Ecto.UUID.generate())
    deliver(hd(jobs()))
    assert {:ok, 0} = Dispatcher.sweep()
    assert Repo.reload!(r).status == :paused
    assert length(jobs()) == 1
  end

  test "unapproved manual work stays off the queue" do
    r = install(Manual)
    assert {:ok, 0} = Dispatcher.sweep()
    assert Repo.reload!(r).token == 0
  end

  test "process death after claim and after committed checkpoint" do
    r = install()

    for action <- [fn -> Store.claim(r.id, :worker) end, fn -> Runner.step(r.id, :worker) end] do
      {_, ref} =
        spawn_monitor(fn ->
          {:ok, _} = action.()
          exit(:lost)
        end)

      assert_receive {:DOWN, ^ref, :process, _, :lost}, 2000

      if Repo.reload!(r).status == :running do
        assert {:ok, 0} = Dispatcher.sweep()

        Repo.query!(
          "UPDATE data_migration_runs SET lease_expires_at=clock_timestamp()-interval '1 second'"
        )
      end

      assert {:ok, 1} = Dispatcher.sweep()
    end

    Enum.each(jobs(), &deliver/1)
    assert %{progress: 2, status: :completed} = Repo.reload!(r)
    assert {:ok, 0} = Dispatcher.sweep()
  end

  test "the sweep timer starts only when cron is disabled" do
    assert {:ok, 60_000} = Dispatcher.init([])
    TestEnv.put_env_on_exit(:goodbase, GoodBase.PgFlow, cron_backend: :auto)
    assert :ignore = Dispatcher.init([])
  end

  test "two supervised timers feed a live worker" do
    r = install()
    Application.put_env(:goodbase, Dispatcher, delay_seconds: 0, interval_ms: 100)
    for id <- [:first, :second], do: start_supervised!({Dispatcher, []}, id: id)
    eventually(fn -> length(jobs()) == 1 end)

    for key <- [{PgFlow, :repo}, {PgFlow, :config}] do
      previous = :persistent_term.get(key, :absent)

      on_exit(fn ->
        if previous == :absent,
          do: :persistent_term.erase(key),
          else: :persistent_term.put(key, previous)
      end)
    end

    on_exit(fn -> PgFlow.FlowRegistry.unregister(Job) end)

    start_supervised!(
      {PgFlow,
       repo: Repo,
       cron_backend: :disabled,
       jobs: [Job],
       worker_options: %{Job => [max_concurrency: 2]},
       min_poll_interval: 50,
       max_poll_interval: 100}
    )

    eventually(fn -> Repo.reload!(r).status == :completed end)
    assert %{max_concurrency: 2} = PgFlow.check_worker(Job)
    assert length(jobs()) == 2
    assert Repo.reload!(r).progress == 2
  end

  defp eventually(fun, n \\ 100)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, n) do
    unless fun.() do
      receive do
      after
        50 -> eventually(fun, n - 1)
      end
    end
  end
end
