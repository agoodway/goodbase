defmodule GoodBase.RuntimeSelectionPeer do
  @moduledoc false
  alias GoodBase.{Hooks, Plugins, Repo, Workloads}
  alias GoodBase.PgFlow, as: Executor
  alias GoodBase.PgFlow.PluginGroup
  alias GoodBase.Plugins.{ClusterLease, Installation, Runtime}

  @id "selection.fixture"
  @app :selection_fixture
  @timer {@app, :timer}
  @jobs {@app, :jobs}
  @dynamic {@app, :dynamic}
  @cluster {@app, :cluster}

  defmodule Owner do
    @moduledoc false
    use GenServer

    def start_link(ctx), do: GenServer.start_link(__MODULE__, ctx, name: ctx.scope)

    @impl true
    def init(ctx) do
      Process.flag(:trap_exit, true)
      {:ok, ctx}
    end

    @impl true
    def terminate(_, %{scope: :cluster}) do
      Process.unregister(:cluster)
      Process.register(self(), :draining)

      receive do
        :finish -> :ok
      after
        4500 -> :ok
      end
    end

    def terminate(_, _), do: :ok
  end

  for {job, queue} <- [
        {First, :selection_first},
        {Second, :selection_second},
        {Dynamic, :selection_dynamic}
      ] do
    defmodule Module.concat(__MODULE__, job) do
      use PgFlow.Job
      use PluginGroup
      @job queue: queue
      perform do
        &__MODULE__.execute_authorized/2
      end

      defp execute(:job, %{"label" => label} = input, _) do
        Repo.query!("INSERT INTO selection.results VALUES ($1, $2)", [
          label,
          Atom.to_string(node())
        ])

        input
      end
    end
  end

  alias __MODULE__.{Dynamic, First, Second}

  defmodule DynamicGroup do
    @moduledoc false
    def definitions, do: %{jobs: [], flows: [], dynamic: [{Dynamic, [scope: :installation]}]}
  end

  def definitions,
    do: %{
      jobs: [{First, [scope: :installation]}, {Second, [scope: :installation]}],
      flows: [],
      dynamic: []
    }

  def workloads, do: [@timer, @jobs, @dynamic, @cluster]
  def current_version, do: 1

  def up(1) do
    Repo.query!("CREATE SCHEMA selection")
    Repo.query!("CREATE TABLE selection.schema_version()")
    Repo.query!("COMMENT ON TABLE selection.schema_version IS 'GoodBase version=1'")
    Repo.query!("CREATE TABLE selection.results(label text, executor text)")
  end

  def down(1), do: Repo.query!("DROP SCHEMA selection CASCADE")

  def manifest do
    %{
      "id" => @id,
      "version" => "1.0.0",
      "format" => 1,
      "host_api" => "~> 1.0",
      "requires" => [],
      "services" => [],
      "schema" => %{"prefix" => "selection", "target" => 1},
      "handlers" => []
    }
  end

  def handle(_, _, _, _), do: :ok

  def registrations do
    [
      row(:workload_source, "source", %{module: __MODULE__}),
      row(:pgflow_group, "jobs", %{module: __MODULE__, workload: @jobs}),
      row(:pgflow_group, "dynamic", %{module: DynamicGroup, workload: @dynamic}),
      row(:runtime, "timer", %{
        scope: :node,
        supervisor: Owner,
        workload: @timer,
        startup: :required
      }),
      row(:runtime, "cluster", %{scope: :cluster, supervisor: Owner, workload: @cluster})
    ]
  end

  defp row(kind, key, options), do: %{kind: kind, key: key, capability: nil, options: options}

  def migrate do
    for name <-
          ~w(install_extensions install_pgmq setup_pgflow create_accounts create_plugin_bindings create_plugin_cluster_leases plugin_installations) do
      [path] =
        Application.app_dir(:goodbase, "priv/repo/migrations/*_#{name}.exs") |> Path.wildcard()

      [{module, _}] = Code.compile_file(path)
      {version, _} = Integer.parse(Path.basename(path))
      :ok = Ecto.Migrator.up(Repo, version, module, log: false)
    end

    up(1)
    :ok
  end

  def prepare do
    {:ok, _} = Application.ensure_all_started(:pgflow)
    Application.put_env(:goodbase, :upstream_apps, [:goodbase])
    modules = [__MODULE__, Owner, DynamicGroup, First, Second, Dynamic]
    :ok = :application.load({:application, @app, [vsn: ~c"1.0.0", modules: modules]})

    Application.put_env(:goodbase, PgFlow,
      repo: Repo,
      signal_strategy: :notify,
      notify_trigger: :pgmq_default,
      notify_fallback_interval: 60_000
    )

    Application.put_env(:goodbase, Plugins,
      registration_validators: [
        runtime: Runtime,
        workload_source: Workloads.Source,
        pgflow_group: PluginGroup
      ]
    )
  end

  def boot(selector) do
    record = %{
      id: @id,
      app: @app,
      entry: __MODULE__,
      owner: @app,
      migration: __MODULE__,
      activation: :installation,
      grants: [],
      allowed_kinds: [:runtime, :workload_source, :pgflow_group]
    }

    if selector == :excluded do
      retained = %{
        id: @id,
        app: @app,
        owner: @app,
        migration: __MODULE__,
        prefix: "selection",
        target: 1
      }

      opts = Application.fetch_env!(:goodbase, Plugins)
      Application.put_env(:goodbase, Plugins, Keyword.put(opts, :retained_migrations, [retained]))
    end

    Application.put_env(
      :goodbase,
      :extra_plugins,
      if(selector == :excluded, do: [], else: [fixture: record])
    )

    Application.put_env(
      :goodbase,
      :workload_selector,
      if(selector == :excluded, do: "all", else: selector)
    )

    {_, catalog, _} = Plugins.prepare!(sources: [])
    :persistent_term.put(Hooks, %Hooks.Runtime{plugins: catalog})
    Workloads.commit!(catalog.selected_workloads)
    children = Executor.children() ++ [{Runtime, name: Runtime, placement: :core}]
    {:ok, pid} = Supervisor.start_link(children, strategy: :one_for_one, name: __MODULE__)
    Process.unlink(pid)
    :ok = Runtime.repair(catalog)

    {Process.whereis(:node), Process.whereis(PgFlow.WorkerSupervisor),
     Supervisor.count_children(Runtime).active}
  end

  def install do
    Repo.insert!(%Installation{
      plugin_id: @id,
      mode: :installation,
      enabled: true,
      status: :active,
      generation: Ecto.UUID.generate(),
      revision: 1,
      contract_id: Plugins.catalog().by_id[@id].contract_id,
      settings_version: 1
    })

    :ok
  end

  def stop, do: Supervisor.stop(__MODULE__)
  def dynamic, do: Executor.start_plugin_worker(@id, "dynamic", Dynamic)
  def enqueue(module, label), do: PgFlow.enqueue(module, %{"label" => label})

  def results do
    Repo.query!("SELECT label, executor FROM selection.results ORDER BY label").rows
  end

  def token do
    Enum.find_value(Supervisor.which_children(Runtime), fn {_, owner, _, _} ->
      :sys.get_state(owner).token
    end)
  end

  def drain do
    {:ok, _} = Task.start(&stop/0)
    :ok
  end

  def expire do
    %{num_rows: 1} =
      Repo.query!("UPDATE plugin_cluster_leases SET expires_at = clock_timestamp()")

    :ok
  end

  def write(token) do
    ClusterLease.write(token, fn ->
      Repo.query!("INSERT INTO selection.results VALUES ('write', $1)", [Atom.to_string(node())])
      {:ok, :written}
    end)
  end
end
