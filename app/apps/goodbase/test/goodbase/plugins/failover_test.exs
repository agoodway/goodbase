defmodule GoodBase.Plugins.PeerFailoverTest do
  use ExUnit.Case, async: true
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{ActivationPeer, Repo}
  alias GoodBase.Plugins.ClusterLease

  setup do
    id = Ecto.UUID.generate()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!("DELETE FROM plugin_cluster_leases WHERE plugin_id=$1", [id])
      end)
    end)

    %{id: id}
  end

  defp peer do
    {:ok, peer, name} =
      :peer.start(%{name: :peer.random_name(), connection: :standard_io, args: [~c"+S", ~c"2"]})

    on_exit(fn -> if Process.alive?(peer), do: :peer.stop(peer) end)
    call = fn m, f, args -> :peer.call(peer, m, f, args, 10_000) end
    :ok = call.(:code, :add_paths, [:code.get_path()])
    %{degraded: false} = call.(ActivationPeer, :boot, [Repo.config(), %{}])
    assert name == call.(Node, :self, [])
    {peer, call}
  end

  @tag timeout: 90_000
  test "a supervised standby starts after the owner node dies without forced expiry", %{id: id} do
    {first, a} = peer()
    {second, b} = peer()

    row = %GoodBase.Plugins.Registration{
      plugin_id: id,
      kind: :runtime,
      key: "pool",
      capability: nil,
      options: %{scope: :cluster, supervisor: ActivationPeer}
    }

    catalog = %GoodBase.Plugins.Catalog{
      order: [id],
      by_id: %{id => %{contract_id: "v1", registrations: [row]}}
    }

    start = fn call ->
      runtime = GoodBase.Plugins.Runtime
      assert :ok = call.(runtime, :reconcile, [runtime, catalog])
    end

    start.(a)
    assert await_pool(a, 30) == 1
    start.(b)
    refute b.(Process, :whereis, [:cluster_pool])
    :peer.stop(first)

    assert [[true]] =
             b.(Repo, :query!, [
               "SELECT expires_at > clock_timestamp() FROM plugin_cluster_leases WHERE plugin_id=$1",
               [id]
             ]).rows

    assert await_pool(b, 420) == 2
    :peer.stop(second)
  end

  defp await_pool(_, 0), do: flunk("cluster pool did not start")

  defp await_pool(call, attempts) do
    if call.(Process, :whereis, [:cluster_pool]) do
      call.(:sys, :get_state, [:cluster_pool])
    else
      Process.sleep(100)
      await_pool(call, attempts - 1)
    end
  end

  test "two nodes fence a surviving owner, then recover after node death", %{id: id} do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    {_, a} = peer()
    {peer, b} = peer()

    expire = fn ->
      Repo.query!(
        "UPDATE plugin_cluster_leases SET expires_at=clock_timestamp() WHERE plugin_id=$1",
        [id]
      )
    end

    assert {:ok, old} = a.(ClusterLease, :claim, [id, "pool", "v1"])
    assert {:ok, :updated} = a.(ClusterLease, :renew, [old])
    assert {:error, :busy} = b.(ClusterLease, :claim, [id, "pool", "v2"])
    expire.()
    assert {:ok, next} = b.(ClusterLease, :claim, [id, "pool", "v2"])
    assert next.fence > old.fence
    assert {:error, :stale_binding} = a.(ClusterLease, :renew, [old])
    assert {:error, :stale_binding} = a.(ClusterLease, :write, [old, &Ecto.UUID.generate/0])
    assert {:error, :stale_binding} = a.(ClusterLease, :release, [old])
    :peer.stop(peer)
    expire.()
    assert {:ok, last} = a.(ClusterLease, :claim, [id, "pool", "v2"])
    assert last.fence > next.fence
    assert {:ok, :written} = ClusterLease.write(last, fn -> {:ok, :written} end)
  end
end

defmodule GoodBase.Plugins.FailoverTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Plugins.ClusterLease
  alias GoodBase.Repo
  alias PgFlow.Worker.Bootstrap

  setup do
    Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)
  end

  test "cluster lease renews during an active write and takeover skips locked writes" do
    id = Ecto.UUID.generate()
    on_exit(fn -> Repo.query!("DELETE FROM plugin_cluster_leases WHERE plugin_id=$1", [id]) end)
    assert {:ok, token} = ClusterLease.claim(id, "pool", "v1")
    parent = self()

    writer =
      Task.async(fn ->
        ClusterLease.write(token, fn ->
          send(parent, :write_locked)

          receive do
            :release_write -> {:ok, :done}
          after
            5000 -> {:error, :timeout}
          end
        end)
      end)

    assert_receive :write_locked, 2000
    assert {:ok, :updated} = ClusterLease.renew(token)

    Repo.query!(
      "UPDATE plugin_cluster_leases SET expires_at=clock_timestamp()-interval '1 second' WHERE plugin_id=$1",
      [id]
    )

    assert {:error, :busy} = ClusterLease.claim(id, "pool", "v1")
    send(writer.pid, :release_write)
    assert {:ok, :done} = Task.await(writer, 5000)
    assert {:ok, next} = ClusterLease.claim(id, "pool", "v1")
    assert next.fence > token.fence
  end

  import GoodBase.AuthorizationFixtures
  alias GoodBase.{Hooks, Plugins, TestEnv}

  alias GoodBase.Plugins.{
    Access,
    Activation,
    Administration,
    Lease,
    Reconciler,
    Registration,
    Runtime
  }

  defmodule Pool do
    def child_spec(ctx), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [ctx]}}

    def start_link(ctx) do
      Agent.start_link(fn ->
        send(Process.whereis(Pool), {:started, self(), ctx})
        ctx
      end)
    end
  end

  defmodule Job do
    use PgFlow.Job
    @job queue: :native_failover
    perform do
      &__MODULE__.execute_authorized/2
    end

    def execute_authorized(input, _) do
      scope =
        account_scope_fixture(
          Repo.get!(GoodBase.Accounts.User, input["user"]),
          Repo.get!(GoodBase.Accounts.Account, input["account"])
        )

      [row] = Enum.filter(Registration.list(Plugins.catalog(), :runtime), &(&1.key == "bound"))

      result =
        with {:ok, {_, _, _, _, %{generation: generation}} = ref} <-
               Access.authorize(scope, row, "plugins:view"),
             true <- generation == input["generation"] do
          ctx = Agent.get(Process.whereis(Job), & &1)

          execute(ctx, ref, input)
        end

      send(Process.whereis(Pool), {:result, input["tag"], result})
      %{"written" => result == {:ok, :written}}
    end

    defp execute(ctx, ref, input) do
      ctx.execute.(ref, fn ->
        if input["pause"] do
          send(Process.whereis(Pool), {:working, self()})

          receive do
            :resume -> :ok
          after
            5000 -> raise "timeout"
          end
        end

        ctx.write.(ref, fn -> {:ok, :written} end)
      end)
    end
  end

  @id "test.failover"
  def manifest,
    do: %{
      "format" => 1,
      "id" => @id,
      "version" => "1.0.0",
      "host_api" => "~> 1.0",
      "requires" => [],
      "handlers" => [],
      "services" => [],
      "schema" => nil
    }

  def handle(_, _, _, _), do: :ok

  def registrations,
    do: [
      %{
        kind: :runtime,
        key: "pool",
        capability: nil,
        options: %{scope: :cluster, supervisor: Pool}
      },
      %{
        kind: :runtime,
        key: "bound",
        capability: "work",
        owns: true,
        options: %{scope: :account, supervisor: Pool}
      },
      %{kind: :workload, key: "imports", capability: nil, options: %{id: :imports, consumer: Job}}
    ]

  defp install do
    Process.register(self(), Pool)
    old = Hooks.runtime()

    :ok =
      :application.load(
        {:application, :failover_fixture, [vsn: ~c"1.0.0", modules: [__MODULE__, Pool, Job]]}
      )

    record = %{
      id: @id,
      app: :failover_fixture,
      entry: __MODULE__,
      grants: [],
      activation: :account,
      allowed_kinds: [:runtime, :workload]
    }

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [record],
      registration_validators: [runtime: Runtime, workload: GoodBase.PgFlow]
    )

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Reconciler.repair()
      Application.unload(:failover_fixture)
      Repo.query!("DELETE FROM plugin_cluster_leases WHERE plugin_id=$1", [@id])
    end)

    Hooks.validate!()
    Reconciler.repair()
    assert_receive {:started, pool, %{scope: :cluster} = ctx}, 2000
    Process.register(pool, Job)
    {pool, ctx}
  end

  defp member do
    %{user: user, account: account} = member_with_template_role("owner")

    on_exit(fn ->
      Repo.delete!(account)
      Repo.delete!(user)
    end)

    scope = account_scope_fixture(user, account)

    attrs = %{
      contract_id: Plugins.catalog().activation[@id].contract_id,
      settings_version: 1,
      settings: %{},
      secret_refs: %{},
      capabilities: ["work"]
    }

    {:ok, row} = Administration.enable(scope, @id, attrs, 0)
    {scope, %{"user" => user.id, "account" => account.id, "generation" => row.generation}, attrs}
  end

  test "account runtimes fence old callbacks across reactivation and lost cluster ownership stops the pool" do
    {pool, cluster} = install()
    {scope, input, attrs} = member()
    Reconciler.repair()
    assert_receive {:started, _, %{scope: :account} = ctx}, 2000
    assert ctx.generation == input["generation"]
    assert {:ok, :written} = ctx.write.(fn -> {:ok, :written} end)
    assert :sent = ctx.effect.(fn _ -> :sent end)
    GoodBase.PluginAccessFixtures.cycle!(scope, @id, attrs)
    Reconciler.repair()
    assert_receive {:started, _, %{scope: :account} = next}, 2000
    assert next.fence > ctx.fence
    assert {:error, :stale_binding} = ctx.write.(fn -> flunk() end)
    assert {:error, :stale_binding} = ctx.effect.(fn _ -> flunk() end)
    assert Process.alive?(pool)

    row = Enum.find(Registration.list(Plugins.catalog(), :runtime), &(&1.key == "bound"))
    {:ok, ref} = Access.authorize(scope, row, "plugins:view")
    assert :sent = cluster.effect.(ref, fn -> :sent end)

    Repo.query!(
      "UPDATE plugin_cluster_leases SET expires_at=clock_timestamp() WHERE plugin_id=$1",
      [@id]
    )

    [{_, owner, _, _}] = Supervisor.which_children(Runtime)
    send(owner, :renew)
    assert_receive {:started, _, %{scope: :cluster} = replacement}, 4000
    refute Process.alive?(pool)
    assert replacement.fence > cluster.fence
    assert {:error, :stale_binding} = cluster.write.(ref, fn -> flunk() end)
    assert {:error, :stale_binding} = cluster.effect.(ref, fn -> flunk() end)
    assert {:ok, :written} = replacement.write.(ref, fn -> {:ok, :written} end)
  end

  test "account runtime lease renews live and terminates on stale binding" do
    install()
    {scope, _input, attrs} = member()
    Reconciler.repair()
    assert_receive {:started, child_pid, %{scope: :account} = ctx}, 2000
    row = Enum.find(Registration.list(Plugins.catalog(), :runtime), &(&1.key == "bound"))
    {:ok, {_, _, _, _, binding}} = Access.authorize(scope, row, "plugins:view")
    ref = Activation.reference(binding)
    id = {ref, :runtime, "bound"}
    [{owner_pid, _}] = Registry.lookup(GoodBase.Plugins.Registry, id)
    owner_monitor = Process.monitor(owner_pid)
    assert {:ok, :updated} = Lease.renew(:sys.get_state(owner_pid).token)
    send(owner_pid, :renew)
    assert Process.alive?(owner_pid)
    assert Process.alive?(child_pid)
    assert ctx.generation == binding.generation

    GoodBase.PluginAccessFixtures.cycle!(scope, @id, attrs)
    send(owner_pid, :renew)
    assert_receive {:DOWN, ^owner_monitor, :process, ^owner_pid, _}, 2000
    refute Process.alive?(child_pid)
  end

  test "installation-mode shared runtime enforces effect transaction guard and permission revocation" do
    Process.register(self(), Pool)
    old = Hooks.runtime()
    inst_id = "test.failover.installation"

    defmodule InstPlugin do
      def validate!(%{kind: :navigation}), do: :ok

      def manifest,
        do: %{
          "format" => 1,
          "id" => "test.failover.installation",
          "version" => "1.0.0",
          "host_api" => "~> 1.0",
          "requires" => [],
          "handlers" => [],
          "services" => [],
          "schema" => nil
        }

      def handle(_, _, _, _), do: :ok

      def registrations,
        do: [
          %{
            kind: :runtime,
            key: "pool",
            capability: nil,
            options: %{scope: :cluster, supervisor: Pool}
          },
          %{
            kind: :navigation,
            key: "view",
            capability: "view",
            owns: true,
            options: %{permission: "plugins:view", path: "/dashboard/inst-effect"}
          }
        ]
    end

    :ok =
      :application.load(
        {:application, :failover_inst_fixture, [vsn: ~c"1.0.0", modules: [InstPlugin, Pool]]}
      )

    record = %{
      id: inst_id,
      app: :failover_inst_fixture,
      entry: InstPlugin,
      grants: [],
      activation: :installation,
      allowed_kinds: [:runtime, :navigation]
    }

    TestEnv.put_env_on_exit(:goodbase, Plugins,
      admitted: [record],
      registration_validators: [runtime: Runtime, navigation: InstPlugin]
    )

    on_exit(fn ->
      :persistent_term.put(Hooks, old)
      Reconciler.repair()
      Application.unload(:failover_inst_fixture)
      Repo.query!("DELETE FROM plugin_cluster_leases WHERE plugin_id=$1", [inst_id])
    end)

    Hooks.validate!()
    {:ok, _} = Plugins.Host.sync()
    Reconciler.repair()
    assert_receive {:started, _pool, %{scope: :cluster} = cluster}, 2000
    %{user: user, account: account} = member_with_template_role("owner")

    on_exit(fn ->
      Repo.delete!(account)
      Repo.delete!(user)
    end)

    scope = account_scope_fixture(user, account)
    [nav] = Registration.list(Plugins.catalog(), :navigation)
    assert {:ok, ref} = Access.authorize(scope, nav, "plugins:view")
    assert :sent = cluster.effect.(ref, fn -> :sent end)

    assert {:ok, {:error, :invalid_state}} =
             Repo.transaction(fn ->
               cluster.effect.(ref, fn -> flunk("effect must not run inside transaction") end)
             end)

    assert {:ok, _} = GoodBase.Authorization.set_account_permissions(account, :custom, [])
    assert {:error, _} = cluster.effect.(ref, fn -> flunk("revoked effect must not run") end)
  end

  test "live PgFlow consumer rechecks a paused write and rejects old queued generations while another account continues" do
    {pool, _} = install()
    {scope, a, attrs} = member()
    {_, b, _} = member()
    TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: Repo, jobs: [])
    TestEnv.put_env_on_exit(:pgflow, :repo, Repo)

    TestEnv.put_env_on_exit(
      :goodbase,
      :selected_workloads,
      MapSet.new([{:failover_fixture, :imports}])
    )

    for key <- [{PgFlow, :repo}, {PgFlow, :config}] do
      old = :persistent_term.get(key, :absent)

      on_exit(fn ->
        if old == :absent, do: :persistent_term.erase(key), else: :persistent_term.put(key, old)
      end)
    end

    on_exit(fn ->
      PgFlow.FlowRegistry.unregister(Job)
      Repo.query!("DELETE FROM pgflow.step_tasks WHERE flow_slug = 'native_failover'")
      Repo.query!("DELETE FROM pgflow.step_states WHERE flow_slug = 'native_failover'")
      Repo.query!("DELETE FROM pgflow.runs WHERE flow_slug = 'native_failover'")
      Repo.query!("DELETE FROM pgflow.workers WHERE queue_name = 'native_failover'")
    end)

    [spec] = GoodBase.PgFlow.children()
    assert {:ok, _} = Bootstrap.prepare(Repo, Job.__pgflow_definition__())
    on_exit(fn -> Repo.query!("SELECT pgmq.purge_queue('native_failover')") end)
    assert {:ok, stale} = PgFlow.enqueue(Job, Map.put(a, "tag", "stale"))
    enabled = GoodBase.PluginAccessFixtures.cycle!(scope, @id, attrs)
    a = Map.put(a, "generation", enabled.generation)
    start_supervised!(spec)
    assert_receive {:result, "stale", false}, 5000
    assert_completed(stale, false)

    assert {:ok, paused} =
             PgFlow.enqueue(Job, Map.merge(a, %{"tag" => "paused", "pause" => true}))

    assert_receive {:working, worker}, 5000
    {:ok, disabled} = Administration.disable(scope, @id, enabled.revision)
    Reconciler.repair()
    assert Process.alive?(pool)
    send(worker, :resume)
    assert_receive {:result, "paused", {:error, _}}, 5000
    assert_completed(paused, false)
    assert {:ok, other} = PgFlow.enqueue(Job, Map.put(b, "tag", "other"))
    assert_receive {:result, "other", {:ok, :written}}, 5000
    assert_completed(other, true)
    {:ok, current} = Administration.enable(scope, @id, attrs, disabled.revision)

    assert {:ok, fresh} =
             PgFlow.enqueue(
               Job,
               Map.merge(a, %{"tag" => "fresh", "generation" => current.generation})
             )

    assert_receive {:result, "fresh", {:ok, :written}}, 5000
    assert_completed(fresh, true)
    assert Process.alive?(pool)
  end

  defp assert_completed(id, written) do
    assert Enum.any?(1..200, fn _ ->
             case Repo.query!(
                    "SELECT output FROM pgflow.runs WHERE run_id::text=$1 AND status='completed'",
                    [id]
                  ).rows do
               [[%{"native_failover" => %{"written" => ^written}}]] ->
                 true

               _ ->
                 Process.sleep(25)
                 false
             end
           end)
  end
end
