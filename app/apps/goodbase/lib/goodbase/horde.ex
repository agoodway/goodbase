defmodule GoodBase.Horde do
  @moduledoc """
  Cluster-wide distributed process registry and dynamic supervisor backed by Horde.

  Starts a shared `GoodBase.Horde.Registry`, `GoodBase.Horde.DynamicSupervisor`,
  and `GoodBase.Horde.ClusterMonitor` under `GoodBase.Horde.Supervisor` so user
  apps can run distributed workers and cluster singletons without modifying
  upstream apps.

  Configure under `config :goodbase, GoodBase.Horde`:

    * `:enabled` - whether to start the Horde supervision tree. Defaults to `true`.
    * `:allowed_modules` - modules permitted under `GoodBase.Horde.DynamicSupervisor`.
      An empty list (default) permits all modules.
    * `:trusted_suffixes` - BEAM node name suffixes accepted by
      `GoodBase.Horde.ClusterMonitor` (for example `[".internal"]`). An empty list
      (default) accepts all visible nodes. Overridden by `CLUSTER_TRUSTED_SUFFIXES`
      when set.
    * `:registry_options` - extra options merged into `Horde.Registry.init/1`.
    * `:supervisor_options` - extra options merged into `Horde.DynamicSupervisor.init/1`.

  Prefix registry keys with a domain tag (for example `{:my_worker, id}`) to
  avoid collisions across subsystems sharing the registry.
  """

  alias GoodBase.Horde.DynamicSupervisor, as: HordeDynamicSupervisor
  alias GoodBase.Horde.Registry, as: HordeRegistry
  alias GoodBase.Horde.Supervisor, as: HordeSupervisor

  @node_events [
    [:goodbase, :horde, :node, :up],
    [:goodbase, :horde, :node, :rejected],
    [:goodbase, :horde, :node, :down]
  ]

  @type child_spec :: Supervisor.child_spec() | {module(), term()} | module()

  @doc "Whether the Horde supervision tree is enabled. Defaults to `true`."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, true) != false

  @doc """
  The children `GoodBase.Application` starts for Horde: `GoodBase.Horde.Supervisor`
  when enabled, or an empty list when disabled.
  """
  @spec children(boolean()) :: [module()]
  def children(enabled? \\ enabled?())
  def children(true), do: [HordeSupervisor]
  def children(false), do: []

  @doc "Returns a `:via` tuple registering `key` in `GoodBase.Horde.Registry`."
  @spec via(term()) :: {:via, Horde.Registry, {HordeRegistry, term()}}
  def via(key), do: {:via, Horde.Registry, {HordeRegistry, key}}

  @doc "Returns a `:via` tuple registering `key` with `value` in `GoodBase.Horde.Registry`."
  @spec via(term(), term()) :: {:via, Horde.Registry, {HordeRegistry, term(), term()}}
  def via(key, value), do: {:via, Horde.Registry, {HordeRegistry, key, value}}

  @doc "Looks up `key` in `GoodBase.Horde.Registry`, returning `[{pid, value}]` or `[]`."
  @spec lookup(term()) :: [{pid(), term()}]
  def lookup(key), do: Horde.Registry.lookup(HordeRegistry, key)

  @doc "Returns the pid registered under `key` in `GoodBase.Horde.Registry`, or `nil`."
  @spec whereis(term()) :: pid() | nil
  def whereis(key) do
    case lookup(key) do
      [{pid, _value}] -> pid
      [] -> nil
    end
  end

  @doc """
  Starts a child process under `GoodBase.Horde.DynamicSupervisor`.

  Returns `{:error, :module_not_allowed}` when `:allowed_modules` is non-empty
  and the child spec's module is not listed.
  """
  @spec start_child(child_spec()) ::
          DynamicSupervisor.on_start_child() | {:error, :module_not_allowed}
  def start_child(child_spec), do: HordeDynamicSupervisor.start_child(child_spec)

  @doc """
  Returns the running process registered under `key`, starting `child_spec`
  under `GoodBase.Horde.DynamicSupervisor` if none is registered.

  Safe to call concurrently from multiple nodes: `{:error, {:already_started, pid}}`
  is normalized to `{:ok, pid}`. Still enforces `:allowed_modules` before lookup.
  """
  @spec ensure_started(term(), child_spec()) ::
          {:ok, pid()} | {:error, :module_not_allowed | term()}
  def ensure_started(key, child_spec) do
    if HordeDynamicSupervisor.allowed_module?(child_spec) do
      do_ensure_started(key, child_spec)
    else
      {:error, :module_not_allowed}
    end
  end

  @doc "Terminates a child process managed by `GoodBase.Horde.DynamicSupervisor`."
  @spec terminate_child(pid()) ::
          :ok | {:error, :not_found} | {:error, {:node_dead_or_shutting_down, String.t()}}
  def terminate_child(pid) when is_pid(pid) do
    Horde.DynamicSupervisor.terminate_child(HordeDynamicSupervisor, pid)
  end

  @doc "Lists children supervised across the cluster by `GoodBase.Horde.DynamicSupervisor`."
  @spec which_children() :: [
          {:undefined, pid() | :restarting, :worker | :supervisor, [module()] | :dynamic}
        ]
  def which_children, do: Horde.DynamicSupervisor.which_children(HordeDynamicSupervisor)

  @doc "Counts children supervised across the cluster by `GoodBase.Horde.DynamicSupervisor`."
  @spec count_children() :: %{
          specs: non_neg_integer(),
          active: non_neg_integer(),
          supervisors: non_neg_integer(),
          workers: non_neg_integer()
        }
  def count_children, do: Horde.DynamicSupervisor.count_children(HordeDynamicSupervisor)

  @doc "Returns current Horde cluster members for both the registry and dynamic supervisor."
  @spec members() :: %{
          registry: [Horde.Cluster.member()],
          supervisor: [Horde.Cluster.member()]
        }
  def members do
    %{
      registry: Horde.Cluster.members(HordeRegistry),
      supervisor: Horde.Cluster.members(HordeDynamicSupervisor)
    }
  end

  @doc "Configured modules permitted under `GoodBase.Horde.DynamicSupervisor`. Empty allows all."
  @spec allowed_modules() :: [module()]
  def allowed_modules, do: Keyword.get(config(), :allowed_modules, [])

  @doc "Configured BEAM node name suffixes accepted by `GoodBase.Horde.ClusterMonitor`."
  @spec trusted_suffixes() :: [String.t()]
  def trusted_suffixes, do: Keyword.get(config(), :trusted_suffixes, [])

  @doc "Extra options merged into `Horde.Registry.init/1`."
  @spec registry_options() :: keyword()
  def registry_options, do: Keyword.get(config(), :registry_options, [])

  @doc "Extra options merged into `Horde.DynamicSupervisor.init/1`."
  @spec supervisor_options() :: keyword()
  def supervisor_options, do: Keyword.get(config(), :supervisor_options, [])

  @doc """
  Telemetry event names emitted by `GoodBase.Horde.ClusterMonitor`.

  Pass to `GoodBase.DebugLog.register(capture: GoodBase.Horde.node_events())`
  to record cluster node transitions in the debug log.
  """
  @spec node_events() :: [:telemetry.event_name()]
  def node_events, do: @node_events

  defp do_ensure_started(key, child_spec) do
    case whereis(key) do
      pid when is_pid(pid) -> {:ok, pid}
      nil -> start_and_normalize(child_spec)
    end
  end

  defp start_and_normalize(child_spec) do
    case start_child(child_spec) do
      {:ok, pid} -> {:ok, pid}
      {:ok, pid, _info} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, _reason} = error -> error
    end
  end

  defp config, do: Application.get_env(:goodbase, __MODULE__, [])
end
