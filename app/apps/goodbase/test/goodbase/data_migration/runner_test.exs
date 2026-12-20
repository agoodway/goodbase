defmodule GoodBase.DataMigration.RunnerTest do
  use GoodBase.DataCase, async: false
  alias GoodBase.DataMigration.{PluginSource, Run, Runner, Store}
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

  defmodule First do
    use GoodBase.DataMigration, owner: "test", version: 1, phase: :pre_deploy
    @impl true
    def run_batch(_, _, _), do: Process.get(:first_result, {:error, :blocked})
  end

  defmodule Dependent do
    use GoodBase.DataMigration,
      owner: "test",
      version: 2,
      phase: :pre_deploy,
      dependencies: [{"test", 1}]

    @impl true
    def run_batch(_, _, _), do: {:done, 1}
  end

  defmodule Empty do
    use GoodBase.DataMigration, owner: "test", version: 3, phase: :pre_deploy
    @impl true
    def run_batch(_, _, _), do: {:done, 0}
  end

  defmodule Manual do
    use GoodBase.DataMigration, owner: "test", version: 4, trigger: :manual
    @impl true
    def run_batch(_, _, _), do: {:done, 1}
  end

  defmodule Cleanup do
    use GoodBase.DataMigration, owner: "test", version: 5, phase: :cleanup
    @impl true
    def run_batch(_, _, _), do: {:done, 1}
  end

  test "failed prerequisite blocks only dependents and empty work completes" do
    {i, [a, b, c]} = install([First, Dependent, Empty])
    assert {:error, %{completed: 1}} = Runner.run_phase(:pre_deploy, i)
    assert [:failed, :pending, :completed] == Enum.map([a, b, c], &Repo.reload!(&1).status)
  end

  test "a transient prerequisite keeps the phase retryable" do
    {i, _} = install([First, Dependent])
    Process.put(:first_result, {:retry, :timeout})
    assert {:retry, _} = Runner.run_phase(:pre_deploy, i)
    assert {:retry, _} = Runner.run_phase(:pre_deploy, i)
  end

  test "manual and cleanup require eligibility and approval even through step" do
    {_, runs} = install([Manual, Cleanup])

    for r <- runs do
      assert {:error, :approval_required} = Runner.step(r.id, :job)
      assert Repo.reload!(r).status == :pending
    end
  end

  test "missing provider and stale worker cannot claim" do
    {i, [r]} = install([Empty])
    Application.put_env(:goodbase, :extra_data_migrations, [])
    assert {:error, _} = Runner.preflight()
    assert {:error, _} = Runner.step(r.id, :job)
    assert Repo.reload!(r).token == 0
    Application.put_env(:goodbase, :extra_data_migrations, test: {"test", Empty})
    {:ok, _} = Store.begin_deploy(%{i | deployment_id: "two", generation: 2})
    assert {:error, :stale_deployment} = Runner.step(r.id, :job)
    assert %Run{token: 0} = Repo.reload!(r)
  end

  defmodule ManualV2 do
    use GoodBase.DataMigration, owner: "test", version: 5, trigger: :manual
    @impl true
    def run_batch(_, _, _), do: {:done, 1}
  end

  test "retiring a required-phase once run does not block subsequent deploys" do
    {i, [a, b]} = install([First, Dependent])
    assert {:error, %{completed: 0}} = Runner.run_phase(:pre_deploy, i)
    a = Repo.reload!(a)
    assert a.status == :failed
    Repo.update!(Ecto.Changeset.change(a, status: :retired))
    assert {:ok, %{completed: 2, pending: 0}} = Runner.run_phase(:pre_deploy, i)
    assert Repo.reload!(b).status == :completed
  end

  test "unstarted manual run allows replacing with a newer manual version" do
    {_i, [_r]} = install([Manual])
    Application.put_env(:goodbase, :extra_data_migrations, test: {"test", ManualV2})
    assert :ok = Runner.preflight()
  end
end
