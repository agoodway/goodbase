Code.require_file("../../fixtures/plugins/acme_native/lib/plugin.ex", __DIR__)

defmodule GoodBase.Plugins.RuntimeTest do
  use GoodBase.DataCase, async: false

  alias AcmeNative.Plugin
  alias GoodBase.Accounts.Scope
  alias GoodBase.AccountsFixtures
  alias GoodBase.{Plugins, Repo, TestEnv, Workloads}
  import GoodBase.AuthorizationFixtures
  alias GoodBase.Plugins.{Access, Administration, Catalog, Registration, Runtime}
  alias PgFlow.Worker.Bootstrap

  defmodule Pool do
    def child_spec(context) do
      %{id: __MODULE__, start: {__MODULE__, :start_link, [context]}, shutdown: :infinity}
    end

    def start_link(context) do
      Agent.start_link(fn ->
        send(Process.whereis(__MODULE__), {:started, self(), context})
        context
      end)
    end
  end

  defmodule Job do
    use PgFlow.Job
    @job queue: :native_import
    perform do
      &__MODULE__.execute_authorized/2
    end

    def execute_authorized(%{"account" => account}, _) do
      send(Process.whereis(Pool), {:attempt, account})
      %{"status" => "denied"}
    end

    def execute_authorized(_, _), do: {:error, :unavailable}
  end

  setup do
    Process.register(self(), Pool)

    :ok =
      :application.load(
        {:application, :acme_native, [vsn: ~c"1.0.0", modules: [Plugin, Pool, Job]]}
      )

    on_exit(fn -> Application.unload(:acme_native) end)

    :ok
  end

  defp candidate(mode, revision \\ 1) do
    runtime = put_in(Plugin.examples().runtime, [:options, :supervisor], Pool)
    workload = put_in(Plugin.examples().workload, [:options, :consumer], Job)
    Process.put(Plugin, [%{runtime | revision: revision}, workload])

    record = %{
      id: "acme.native",
      app: :acme_native,
      entry: Plugin,
      grants: [],
      activation: mode,
      allowed_kinds: [:runtime, :workload]
    }

    Catalog.build!([record], %GoodBase.Hooks.Catalog{})
  end

  test "rejects unsupported ownership and unguarded jobs" do
    scope = :unknown

    assert_raise ArgumentError, fn ->
      Runtime.validate!(%{
        Plugin.examples().runtime
        | options: %{supervisor: Pool, scope: scope}
      })
    end

    assert_raise ArgumentError, fn -> Runtime.validate!(Plugin.examples().runtime) end

    for consumer <- [Plugin, GoodBase.Audit.DeliverJob] do
      assert_raise ArgumentError, fn ->
        GoodBase.PgFlow.validate!(
          put_in(Plugin.examples().workload, [:options, :consumer], consumer)
        )
      end
    end
  end

  test "node child restarts, reconciles by contract and has no ambient authority" do
    sup = start_supervised!(Runtime)
    catalog = candidate(:installation)
    assert :ok = Runtime.reconcile(sup, catalog)
    assert_receive {:started, pid, ctx}
    assert %{plugin_id: "acme.native", key: "native", scope: :node} = ctx
    refute Map.has_key?(ctx, :account_id)

    for callback <- [ctx.execute, ctx.write, ctx.effect] do
      assert {:error, :unavailable} = callback.(:account, fn -> flunk() end)
    end

    assert :ok = Runtime.reconcile(sup, catalog)
    assert [{_, owner, _, _}] = Supervisor.which_children(sup)
    assert Process.alive?(pid)
    Process.exit(pid, :kill)
    assert_receive {:started, restarted, _}, 1000
    assert [{_, ^owner, _, _}] = Supervisor.which_children(sup)
    inner_sup = :sys.get_state(owner).supervisor
    [{inner_id, ^restarted, _, _}] = Supervisor.which_children(inner_sup)
    assert {:ok, %{shutdown: 5000}} = :supervisor.get_childspec(inner_sup, inner_id)
    assert :ok = Runtime.reconcile(sup, candidate(:installation, 2))
    refute Process.alive?(restarted)
    assert_receive {:started, replacement, _}
    assert :ok = Runtime.reconcile(sup, %Catalog{})
    refute Process.alive?(replacement)
  end

  defmodule FailingChild do
    def child_spec(context) do
      %{id: __MODULE__, start: {__MODULE__, :start_link, [context]}}
    end

    def start_link(_context) do
      send(Process.whereis(Pool), :start_attempt)
      {:error, :downstream_unavailable}
    end
  end

  test "failing node and cluster runtimes back off without taking down Runtime or siblings" do
    :ok =
      Application.unload(:acme_native)

    :ok =
      :application.load(
        {:application, :acme_native, [vsn: ~c"1.0.0", modules: [Plugin, Pool, Job, FailingChild]]}
      )

    healthy = %{
      Plugin.examples().runtime
      | key: "healthy",
        options: %{scope: :node, supervisor: Pool}
    }

    broken_node = %{
      Plugin.examples().runtime
      | key: "broken-node",
        options: %{scope: :node, supervisor: FailingChild}
    }

    broken_cluster = %{
      Plugin.examples().runtime
      | key: "broken-cluster",
        options: %{scope: :cluster, supervisor: FailingChild}
    }

    Process.put(Plugin, [healthy, broken_node, broken_cluster])

    record = %{
      id: "acme.native",
      app: :acme_native,
      entry: Plugin,
      grants: [],
      activation: :installation,
      allowed_kinds: [:runtime]
    }

    catalog = Catalog.build!([record], %GoodBase.Hooks.Catalog{})
    sup = start_supervised!(Runtime)

    on_exit(fn ->
      Repo.query!("DELETE FROM plugin_cluster_leases WHERE plugin_id = $1", ["acme.native"])
    end)

    assert :ok = Runtime.reconcile(sup, catalog)
    assert_receive {:started, healthy_pid, _}, 1000

    for _ <- 1..4 do
      assert_receive :start_attempt, 1500
    end

    assert Process.alive?(sup)
    assert Process.alive?(healthy_pid)
    assert length(Supervisor.which_children(sup)) == 3
  end

  def validate!(_), do: :ok

  for mode <- [:installation, :account] do
    test "one node pool rechecks both accounts in #{mode} mode" do
      check_pool(unquote(mode))
    end
  end

  test "installation infrastructure precedes sync and survives suspension without granting effects" do
    install_pool(:installation, [])
    %{account: account, user: user} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    admin = Scope.for_user(AccountsFixtures.superadmin_fixture())
    catalog = Plugins.catalog()
    [row] = Registration.list(catalog, :navigation)
    id = row.plugin_id
    Plugins.Reconciler.repair()
    assert_receive {:started, shared, %{scope: :node} = ctx}, 1000
    assert {:error, :unavailable} = Access.authorize(scope, row, "plugins:view")
    assert {:ok, _} = Plugins.Host.sync()
    assert {:ok, request} = Access.authorize(scope, row, "plugins:view")
    assert :allowed = ctx.execute.(request, &allowed/0)
    Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")
    assert {:ok, _} = Plugins.Host.disable(admin, id, 1)
    assert {:error, _} = ctx.effect.(request, fn -> flunk() end)
    Plugins.Reconciler.repair()
    assert Process.alive?(shared)

    attrs = %{
      contract_id: catalog.activation[id].contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: ["read"]
    }

    Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")
    assert {:ok, _} = Plugins.Host.enable(admin, id, attrs, 2)
    assert {:ok, fresh} = Access.authorize(scope, row, "plugins:view")
    assert :allowed = ctx.execute.(fresh, &allowed/0)
    assert {:error, _} = ctx.execute.(request, fn -> flunk() end)
    assert :ok = Runtime.reconcile(Runtime, %Catalog{})
    refute Process.alive?(shared)
  end

  test "disable retires account children immediately and re-enable cannot revive stale callbacks" do
    account_child = %{
      Plugin.examples().runtime
      | key: "account",
        capability: "read",
        options: %{scope: :account, supervisor: Pool, workload: {:acme_native, :imports}}
    }

    workload = put_in(Plugin.examples().workload, [:options, :consumer], Job)
    TestEnv.put_env_on_exit(:goodbase, :workload_selector, "none")
    install_pool(:account, [account_child, workload])
    %{account: account, user: user} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    catalog = Plugins.catalog()
    [row] = Registration.list(catalog, :navigation)
    id = row.plugin_id

    attrs = %{
      contract_id: catalog.activation[id].contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: ["read"]
    }

    Plugins.Reconciler.repair()
    assert_receive {:started, shared, %{scope: :node} = pool}, 1000
    refute_receive {:started, _, %{scope: :account}}
    assert {:error, _} = Access.authorize(scope, row, "plugins:view")
    assert {:ok, _} = Administration.enable(scope, id, attrs, 0)
    Plugins.Reconciler.repair()
    refute_receive {:started, _, %{scope: :account}}
    Application.put_env(:goodbase, :workload_selector, "acme_native:imports")
    GoodBase.Hooks.validate!()
    Plugins.Reconciler.repair()
    assert_receive {:started, child, %{scope: :account} = first}, 1000
    assert {:ok, request} = Access.authorize(scope, row, "plugins:view")
    assert :allowed = pool.execute.(request, &allowed/0)
    assert {:ok, :allowed} = first.write.(fn -> {:ok, :allowed} end)
    Application.put_env(:goodbase, :workload_selector, "none")
    GoodBase.Hooks.validate!()
    assert {:error, :stale_binding} = first.write.(fn -> {:ok, :stale} end)
    Application.put_env(:goodbase, :workload_selector, "acme_native:imports")
    GoodBase.Hooks.validate!()
    Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")
    assert {:ok, _} = Administration.disable(scope, id, 1)
    assert {:error, _} = pool.execute.(request, fn -> flunk() end)
    assert {:error, _} = first.effect.(fn _ -> flunk() end)
    Plugins.Reconciler.repair()
    refute Process.alive?(child)
    assert Process.alive?(shared)
    Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")
    assert {:ok, _} = Administration.enable(scope, id, attrs, 2)
    Plugins.Reconciler.repair()
    assert_receive {:started, _, %{scope: :account} = second}, 1000
    refute second.generation == first.generation
    assert {:error, _} = first.write.(fn -> flunk() end)
    assert {:ok, fresh} = Access.authorize(scope, row, "plugins:view")
    assert :allowed = pool.execute.(fresh, &allowed/0)
    assert {:error, _} = pool.execute.(request, fn -> flunk() end)
    assert :ok = Runtime.reconcile(Runtime, %Catalog{})
    refute Process.alive?(shared)
    assert {:error, _} = pool.execute.(fresh, fn -> flunk() end)
    Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")
    assert {:ok, _} = Administration.disable(scope, id, 3)
    Plugins.Reconciler.repair()
  end

  defp install_pool(mode, extra) do
    runtime = put_in(Plugin.examples().runtime, [:options, :supervisor], Pool)

    nav = %{
      Plugin.examples().navigation
      | owns: true,
        options: %{permission: "plugins:view", path: "/dashboard/native"}
    }

    Process.put(Plugin, [runtime, nav | extra])

    record = %{
      id: "acme.native",
      app: :acme_native,
      entry: Plugin,
      grants: [],
      activation: mode,
      allowed_kinds: [:runtime, :navigation, :workload]
    }

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [record],
      registration_validators: [
        runtime: Runtime,
        navigation: __MODULE__,
        workload: GoodBase.PgFlow
      ]
    )

    old = GoodBase.Hooks.runtime()

    on_exit(fn ->
      :persistent_term.put(GoodBase.Hooks, old)
      Plugins.Reconciler.repair()
    end)

    GoodBase.Hooks.validate!()
  end

  defp check_pool(mode) do
    install_pool(mode, [])
    if mode == :installation, do: Plugins.Host.sync()
    catalog = Plugins.catalog()
    [row] = Registration.list(catalog, :navigation)
    sup = start_supervised!(Runtime)
    :ok = Runtime.reconcile(sup, catalog)
    assert_receive {:started, pid, _}

    for binding <- [true, false] do
      Repo.query!("SELECT set_config('goodbase.plugin_read','off',true)")
      %{account: account, user: user} = member_with_template_role("owner")
      scope = account_scope_fixture(user, account)

      if mode == :account and binding do
        attrs = %{
          contract_id: catalog.activation[row.plugin_id].contract_id,
          settings_version: 1,
          settings: %{},
          secret_refs: %{},
          capabilities: ["read"]
        }

        assert {:ok, _} = Administration.enable(scope, row.plugin_id, attrs, 0)
      end

      request =
        case Access.authorize(scope, row, "plugins:view") do
          {:ok, ref} -> ref
          {:error, :unavailable} -> nil
        end

      vectors = Enum.filter(Plugin.vectors(), &(&1.mode == mode and &1.binding == binding))
      check_permissions(pid, request, account, vectors)
    end

    assert [{_, owner, _, _}] = Supervisor.which_children(sup)
    assert [{_, ^pid, _, _}] = Supervisor.which_children(:sys.get_state(owner).supervisor)
  end

  defp allowed, do: :allowed

  defp check_permissions(pid, request, account, vectors) do
    for vector <- vectors do
      unless vector.permission do
        assert {:ok, _} = GoodBase.Authorization.set_account_permissions(account, :custom, [])
      end

      result = Agent.get(pid, fn ctx -> ctx.execute.(request, &allowed/0) end)

      if vector.allowed do
        assert result == :allowed
      else
        assert {:error, _} = result
      end
    end
  end

  defmodule DynamicPool do
    use Agent

    def start_link(_) do
      with {:ok, pid} <- GoodBase.PgFlow.start_worker(Job) do
        send(Process.whereis(Pool), {:worker, pid})
        Agent.start_link(fn -> pid end)
      end
    end
  end

  test "a required owner can start a real dynamic worker on the single core executor" do
    alias GoodBase.DataMigration.Dispatcher
    TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: Repo, jobs: [])
    TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new())
    TestEnv.put_env_on_exit(:pgflow, :repo, Repo)
    assert [] == Dispatcher.children()
    assert [] == GoodBase.PgFlow.children()
    key = {:goodbase, :pgflow}
    Workloads.commit!(MapSet.new([key]))
    assert [Dispatcher] == Dispatcher.children()

    for key <- [{PgFlow, :repo}, {PgFlow, :config}] do
      previous = :persistent_term.get(key, :absent)

      on_exit(fn ->
        if previous == :absent,
          do: :persistent_term.erase(key),
          else: :persistent_term.put(key, previous)
      end)
    end

    on_exit(fn -> PgFlow.FlowRegistry.unregister(Job) end)

    row = %Registration{
      kind: :runtime,
      plugin_id: "example",
      key: "dynamic",
      capability: nil,
      options: %{scope: :node, supervisor: DynamicPool, workload: key, startup: :required}
    }

    catalog = %Catalog{
      order: ["example"],
      by_id: %{"example" => %{contract_id: "one", registrations: [row]}},
      selected_workloads: MapSet.new([key])
    }

    catalog = %{catalog | lifecycle: Plugins.LifecyclePolicy.budgets!(catalog)}

    children =
      GoodBase.PgFlow.children() ++
        [{Runtime, placement: :core, name: DynamicPool, catalog: catalog}] ++
        Dispatcher.children()

    assert [{PgFlow, _}, {Runtime, _}, Dispatcher] = children
    {:ok, tree} = Supervisor.start_link(children, strategy: :one_for_one)
    assert_receive {:worker, pid}
    assert Process.alive?(pid)
    assert :ok = Supervisor.stop(tree)
    refute Process.alive?(pid)
  end

  test "producer can enqueue while only the selected workload starts a job" do
    TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: Repo, jobs: [])
    TestEnv.put_env_on_exit(:pgflow, :repo, Repo)
    TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new())
    catalog = candidate(:account)
    key = {:acme_native, :imports}

    Plugins.with_candidate(catalog, fn ->
      assert [] = GoodBase.PgFlow.children()
      assert Job in GoodBase.PgFlow.runtime_opts()[:jobs]
      assert :disabled = GoodBase.PgFlow.start_worker(Job, workload: key)
      assert {:ok, _} = Bootstrap.prepare(Repo, Job.__pgflow_definition__())
      assert {:ok, id} = PgFlow.enqueue(Job, %{"account" => "disabled"})

      assert [["queued", 0]] =
               Repo.query!(
                 "SELECT status, attempts_count FROM pgflow.step_tasks WHERE run_id::text = $1",
                 [id]
               ).rows

      Workloads.commit!(MapSet.new([{:goodbase, :pgflow}]))
      TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: Repo, jobs: [Job])
      assert [{PgFlow, core}] = GoodBase.PgFlow.children()
      refute Job in core[:jobs]
      assert :disabled = GoodBase.PgFlow.start_worker(Job)
      Workloads.commit!(Workloads.select!(Workloads.Catalog.list(catalog), "acme_native:imports"))
      assert [{PgFlow, opts}] = GoodBase.PgFlow.children()
      assert opts[:jobs] == [Job]
      assert GoodBase.PgFlow.consumer?(key)
      assert {:error, :unavailable} = Job.perform(%{}, %{})

      for key <- [{PgFlow, :repo}, {PgFlow, :config}] do
        previous = :persistent_term.get(key, :absent)

        on_exit(fn ->
          if previous == :absent,
            do: :persistent_term.erase(key),
            else: :persistent_term.put(key, previous)
        end)
      end

      on_exit(fn -> PgFlow.FlowRegistry.unregister(Job) end)
      start_supervised!({PgFlow, opts})
      assert_receive {:attempt, "disabled"}, 5000
    end)
  end
end
