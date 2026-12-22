defmodule GoodBase.Plugins.RuntimeBootTest do
  use ExUnit.Case, async: false

  alias GoodBase.Plugins.{Catalog, LifecyclePolicy, Registration, Runtime}
  alias GoodBase.TestEnv

  @key {"example.media", "pool"}
  @workload {:example, :media}

  defmodule Child do
    use GenServer

    def start_link(context) do
      send(Process.whereis(__MODULE__), {:attempt, self()})

      receive do
        :ok -> GenServer.start_link(__MODULE__, context)
        :ignore -> :ignore
        :fail -> {:error, :failed}
      end
    end

    @impl true
    def init(context) do
      Process.flag(:trap_exit, true)
      send(Process.whereis(__MODULE__), {:running, self(), context})
      {:ok, context}
    end

    @impl true
    def terminate(_, _) do
      send(Process.whereis(__MODULE__), {:drain, self()})

      receive do
        :finish -> :ok
      end
    end
  end

  setup do
    Process.register(self(), Child)

    TestEnv.put_env_on_exit(:goodbase, Runtime, startup_timeout_ms: 200)

    on_exit(fn ->
      if pid = Process.whereis(__MODULE__), do: Supervisor.stop(pid)
    end)
  end

  defp catalog(ms \\ 100) do
    row = %Registration{
      plugin_id: elem(@key, 0),
      key: elem(@key, 1),
      kind: :runtime,
      capability: nil,
      options: %{
        scope: :node,
        startup: :required,
        workload: @workload,
        supervisor: Child,
        shutdown_ms: ms
      }
    }

    %Catalog{
      order: [row.plugin_id],
      by_id: %{
        row.plugin_id => %{
          registrations: [row],
          contract_id: "v1",
          placements: %{elem(@key, 1) => :web}
        }
      },
      selected_workloads: MapSet.new([@workload]),
      lifecycle: %{@key => LifecyclePolicy.resolve!(row, %{})}
    }
  end

  defp boot(catalog) do
    Task.async(fn ->
      Process.flag(:trap_exit, true)

      case Runtime.start_link(name: __MODULE__, placement: :web, catalog: catalog) do
        {:ok, pid} ->
          Process.unlink(pid)
          {:ok, pid}

        error ->
          error
      end
    end)
  end

  defp ready?(catalog), do: Runtime.ready?(catalog, %{web: __MODULE__})

  test "required startup fails on ignore, error or deadline and never advertises readiness" do
    for reply <- [:ignore, :fail, :timeout] do
      task = boot(catalog())
      assert_receive {:attempt, starter}, 1000
      refute ready?(catalog())
      if reply != :timeout, do: send(starter, reply)
      assert {:error, _} = Task.await(task, 1000)
      refute Process.alive?(starter)
      refute ready?(catalog())
    end
  end

  test "only the selected placement boots, adopts once, loses readiness and recovers" do
    catalog = catalog()
    core = start_supervised!({Runtime, placement: :core, catalog: catalog, name: CoreTestRuntime})
    assert [] == Supervisor.which_children(core)
    GoodBase.Plugins.with_candidate(catalog, fn -> refute Runtime.ready?() end)
    task = boot(catalog)
    assert_receive {:attempt, starter}, 1000
    assert nil == Task.yield(task, 10)
    send(starter, :ok)
    assert {:ok, sup} = Task.await(task)
    assert_receive {:running, child, ctx}
    assert ctx.shutdown_ms == 100
    assert ready?(catalog)
    assert :ok = Runtime.reconcile(sup, catalog, :web)
    assert [{id, owner, _, _}] = Supervisor.which_children(sup)
    assert {:ok, %{shutdown: 1600}} = :supervisor.get_childspec(sup, id)
    ref = Process.monitor(child)
    Process.exit(child, :kill)
    assert_receive {:DOWN, ^ref, _, ^child, :killed}
    refute ready?(catalog)
    assert_receive {:attempt, next}, 1000
    send(next, :ok)
    assert_receive {:running, replacement, _}
    assert [{_, ^owner, _, _}] = Supervisor.which_children(sup)
    :sys.get_state(owner)
    assert ready?(catalog)

    stop =
      Task.async(fn ->
        Runtime.reconcile(sup, %{catalog | selected_workloads: MapSet.new()}, :web)
      end)

    assert_receive {:drain, ^replacement}
    refute ready?(catalog)
    send(replacement, :finish)
    assert :ok = Task.await(stop)
    assert [] == Supervisor.which_children(sup)
    Supervisor.stop(sup)
  end

  test "a stuck drain is killed before removal, without restart" do
    task = boot(catalog(30))
    assert_receive {:attempt, starter}, 1000
    send(starter, :ok)
    assert {:ok, sup} = Task.await(task)
    assert_receive {:running, child, _}
    ref = Process.monitor(child)
    assert :ok = Runtime.reconcile(sup, %Catalog{}, :web)
    assert_receive {:DOWN, ^ref, :process, ^child, :killed}
    refute_receive {:attempt, _}
    Supervisor.stop(sup)
  end

  test "reselection waits for the outgoing child to finish draining" do
    task = boot(catalog(1000))
    assert_receive {:attempt, starter}, 1000
    send(starter, :ok)
    assert {:ok, sup} = Task.await(task)
    assert_receive {:running, old, _}
    stop = Task.async(fn -> Runtime.reconcile(sup, %Catalog{}, :web) end)
    assert_receive {:drain, ^old}
    refute ready?(catalog())
    restart = Task.async(fn -> Runtime.reconcile(__MODULE__, catalog(), :web) end)
    refute_receive {:attempt, _}, 30
    send(old, :finish)
    assert :ok = Task.await(stop)
    assert_receive {:attempt, next}, 1000
    refute Process.alive?(old)
    send(next, :ok)
    assert :ok = Task.await(restart)
    assert_receive {:running, new, %{shutdown_ms: 100}}
    assert ready?(catalog())
    stop = Task.async(fn -> Supervisor.stop(sup) end)
    assert_receive {:drain, ^new}
    send(new, :finish)
    Task.await(stop)
  end

  test "provider must cover sequential shutdown and host overhead, or verify pre-drain before stop" do
    for deadline <- [nil, 300_000, 306_500] do
      assert_raise ArgumentError, fn -> Runtime.check_deadline!(306_500, deadline, 1000) end
    end

    assert :ok = Runtime.check_deadline!(306_500 + 6500, 314_000, 1000)

    GoodBase.Plugins.with_candidate(catalog(), fn ->
      assert_raise ArgumentError, fn -> Runtime.preflight!() end

      TestEnv.put_env_on_exit(:goodbase, Runtime,
        provider_deadline_ms: 3000,
        host_shutdown_ms: 1000
      )

      assert :ok = Runtime.preflight!()

      TestEnv.put_env_on_exit(:goodbase, Runtime,
        provider_deadline_ms: 320_000,
        provider_ceiling_ms: 300_000,
        host_shutdown_ms: 1000
      )

      assert_raise ArgumentError, fn -> Runtime.preflight!() end
    end)

    assert {:error, :busy} = Runtime.drain_then_stop(fn -> {:error, :busy} end, fn -> flunk() end)
  end
end
