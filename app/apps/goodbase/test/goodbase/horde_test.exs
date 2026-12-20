defmodule GoodBase.HordeTest do
  use ExUnit.Case, async: false

  @moduletag :horde

  import ExUnit.CaptureLog

  alias GoodBase.Horde, as: BaseHorde
  alias GoodBase.Horde.ClusterMonitor
  alias GoodBase.Horde.DynamicSupervisor, as: HordeDynamicSupervisor
  alias GoodBase.Horde.Registry, as: HordeRegistry
  alias GoodBase.Horde.Supervisor, as: HordeSupervisor

  defmodule TestWorker do
    use GenServer

    def start_link(opts) do
      name = Keyword.fetch!(opts, :name)
      GenServer.start_link(__MODULE__, opts, name: name)
    end

    @impl true
    def init(opts), do: {:ok, opts}
  end

  defp put_horde_config(overrides) do
    original = Application.get_env(:goodbase, BaseHorde)
    merged = Keyword.merge(original || [], overrides)
    Application.put_env(:goodbase, BaseHorde, merged)

    on_exit(fn ->
      if is_nil(original) do
        Application.delete_env(:goodbase, BaseHorde)
      else
        Application.put_env(:goodbase, BaseHorde, original)
      end
    end)
  end

  describe "supervision and membership" do
    test "Horde.Supervisor is supervised under GoodBase.Supervisor with ordered children" do
      top_ids =
        GoodBase.Supervisor
        |> Supervisor.which_children()
        |> Enum.map(fn {id, _, _, _} -> id end)

      assert HordeSupervisor in top_ids

      # which_children returns children in reverse start order.
      child_ids =
        HordeSupervisor
        |> Supervisor.which_children()
        |> Enum.map(fn {id, _, _, _} -> id end)
        |> Enum.reverse()

      assert child_ids == [HordeRegistry, HordeDynamicSupervisor, ClusterMonitor]
    end

    test "registry and dynamic supervisor include the local node as a member" do
      %{registry: registry_members, supervisor: supervisor_members} = BaseHorde.members()

      assert {HordeRegistry, node()} in registry_members
      assert {HordeDynamicSupervisor, node()} in supervisor_members
    end

    test "enabled?/0 and children/1 toggle the supervision subtree" do
      assert BaseHorde.enabled?()
      assert BaseHorde.children(true) == [HordeSupervisor]
      assert BaseHorde.children(false) == []

      put_horde_config(enabled: false)
      refute BaseHorde.enabled?()
      assert BaseHorde.children() == []
    end
  end

  describe "registry helpers" do
    test "via/1, via/2, lookup/1, and whereis/1 locate registered processes" do
      key = {:test_worker, make_ref()}
      assert BaseHorde.whereis(key) == nil
      assert BaseHorde.lookup(key) == []

      pid = start_supervised!({TestWorker, name: BaseHorde.via(key, :meta)})

      assert_eventually(fn -> BaseHorde.whereis(key) == pid end)
      assert BaseHorde.lookup(key) == [{pid, :meta}]

      ref = Process.monitor(pid)
      stop_supervised!(TestWorker)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      assert BaseHorde.whereis(key) == nil
    end

    test "two Horde registries as mutual members sync registered processes" do
      reg_a_name = :"test_horde_reg_a_#{System.unique_integer([:positive])}"
      reg_b_name = :"test_horde_reg_b_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Horde.Registry,
         keys: :unique,
         name: reg_a_name,
         members: [reg_a_name, reg_b_name],
         delta_crdt_options: [sync_interval: 100]},
        id: reg_a_name
      )

      start_supervised!(
        {Horde.Registry,
         keys: :unique,
         name: reg_b_name,
         members: [reg_a_name, reg_b_name],
         delta_crdt_options: [sync_interval: 100]},
        id: reg_b_name
      )

      key = {:cross_node, make_ref()}
      pid = start_supervised!({TestWorker, name: {:via, Horde.Registry, {reg_a_name, key}}})

      assert_eventually(fn ->
        Horde.Registry.lookup(reg_b_name, key) == [{pid, nil}]
      end)
    end
  end

  describe "dynamic supervision" do
    test "start_child/1, which_children/0, count_children/0, and terminate_child/1 manage workers" do
      key = {:supervised_worker, make_ref()}

      child_spec = %{
        id: key,
        start: {TestWorker, :start_link, [[name: BaseHorde.via(key)]]},
        restart: :temporary
      }

      assert {:ok, pid} = BaseHorde.start_child(child_spec)
      on_exit(fn -> BaseHorde.terminate_child(pid) end)

      assert_eventually(fn -> BaseHorde.whereis(key) == pid end)
      assert BaseHorde.count_children().active >= 1

      assert Enum.any?(BaseHorde.which_children(), fn {_id, child_pid, _, _} ->
               child_pid == pid
             end)

      ref = Process.monitor(pid)
      assert :ok = BaseHorde.terminate_child(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    end

    test "ensure_started/2 is idempotent and normalizes already_started races" do
      key = {:singleton_worker, make_ref()}

      child_spec = %{
        id: key,
        start: {TestWorker, :start_link, [[name: BaseHorde.via(key)]]},
        restart: :temporary
      }

      assert {:ok, pid} = BaseHorde.ensure_started(key, child_spec)
      on_exit(fn -> BaseHorde.terminate_child(pid) end)

      assert {:ok, ^pid} = BaseHorde.ensure_started(key, child_spec)

      # Simulate a lookup miss where Horde.DynamicSupervisor returns {:error, {:already_started, pid}}.
      assert {:ok, ^pid} = BaseHorde.ensure_started({:stale_lookup_key, make_ref()}, child_spec)
    end
  end

  describe "module allowlist" do
    test "allows any module when allowed_modules is empty" do
      put_horde_config(allowed_modules: [])

      assert HordeDynamicSupervisor.allowed_module?(TestWorker)
      assert HordeDynamicSupervisor.allowed_module?({TestWorker, []})
      assert HordeDynamicSupervisor.allowed_module?(%{start: {TestWorker, :start_link, [[]]}})
    end

    test "rejects modules outside allowed_modules across child spec shapes" do
      put_horde_config(allowed_modules: [TestWorker])

      assert HordeDynamicSupervisor.allowed_module?(TestWorker)
      assert HordeDynamicSupervisor.allowed_module?({TestWorker, []})
      assert HordeDynamicSupervisor.allowed_module?(%{start: {TestWorker, :start_link, [[]]}})

      refute HordeDynamicSupervisor.allowed_module?(Agent)
      refute HordeDynamicSupervisor.allowed_module?({Agent, fn -> :ok end})

      refute HordeDynamicSupervisor.allowed_module?(%{
               start: {Agent, :start_link, [fn -> :ok end]}
             })

      capture_log(fn ->
        refute HordeDynamicSupervisor.allowed_module?({nil, []})
        refute HordeDynamicSupervisor.allowed_module?(false)
        refute HordeDynamicSupervisor.allowed_module?(%{id: :missing_start})
      end)

      disallowed_spec = %{
        id: make_ref(),
        start: {Agent, :start_link, [fn -> :ok end]},
        restart: :temporary
      }

      assert {:error, :module_not_allowed} = BaseHorde.start_child(disallowed_spec)

      assert {:error, :module_not_allowed} =
               BaseHorde.ensure_started({:disallowed, make_ref()}, disallowed_spec)
    end

    test "ensure_started/2 rejects disallowed modules even when the key is already registered" do
      key = {:already_registered, make_ref()}
      _pid = start_supervised!({TestWorker, name: BaseHorde.via(key)})

      put_horde_config(allowed_modules: [TestWorker])

      disallowed_spec = %{
        id: key,
        start: {Agent, :start_link, [fn -> :ok end]},
        restart: :temporary
      }

      assert {:error, :module_not_allowed} = BaseHorde.ensure_started(key, disallowed_spec)
    end

    test "accepts modules listed in allowed_modules" do
      put_horde_config(allowed_modules: [TestWorker])
      key = {:allowed_worker, make_ref()}

      child_spec = %{
        id: key,
        start: {TestWorker, :start_link, [[name: BaseHorde.via(key)]]},
        restart: :temporary
      }

      assert {:ok, pid} = BaseHorde.start_child(child_spec)
      on_exit(fn -> BaseHorde.terminate_child(pid) end)
      assert_eventually(fn -> BaseHorde.whereis(key) == pid end)
    end
  end

  describe "option merging" do
    test "Registry.init/1 merges config and opts while preserving keys: :unique" do
      put_horde_config(registry_options: [delta_crdt_options: [sync_interval: 500]])

      assert {:ok, flags} = HordeRegistry.init(members: [:custom_member], keys: :duplicate)
      assert flags.keys == :unique
      assert flags.members == [:custom_member]
      assert flags.delta_crdt_options.sync_interval == 500
    end

    test "DynamicSupervisor.init/1 merges config and opts while preserving strategy: :one_for_one" do
      put_horde_config(supervisor_options: [process_redistribution: :active])

      assert {:ok, flags} =
               HordeDynamicSupervisor.init(members: [:custom_member], strategy: :rest_for_one)

      assert flags.strategy == :one_for_one
      assert flags.members == [:custom_member]
      assert flags.process_redistribution == :active
    end
  end

  defp assert_eventually(fun, attempts \\ 100) do
    if fun.() do
      :ok
    else
      if attempts > 0 do
        receive do
        after
          10 -> assert_eventually(fun, attempts - 1)
        end
      else
        flunk("condition not met before timeout")
      end
    end
  end
end
