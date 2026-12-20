defmodule GoodBase.PgFlow do
  @moduledoc """
  Declarative configuration merging and runtime worker startup for `PgFlow`.

  Upstream configures the base `PgFlow` supervisor in `config/runtime.exs` for
  non-test boots. Optional upstream apps and user apps extend it without editing
  `config/runtime.exs` in two ways:

    * Declaratively at boot, via keyword-merged `:extra_pgflow_jobs` /
      `:extra_pgflow_flows` (`key: false` removes an entry; values may be a
      single module or list of modules) and/or `config :goodbase, GoodBase.PgFlow`
      (`jobs: [...]`, `flows: [...]`, `max_concurrency: ...`, `signal_strategy: ...`).
    * Dynamically after `:goodbase` starts, via `start_worker/2`, which starts
      the worker and wires PostgreSQL `NOTIFY` triggers and listener
      registration when `signal_strategy: :notify` is active.

  By default, `goodbase:pgflow` owns both kinds of workers. To assign a
  group to another declared workload, map its registration key to the
  exact app atom or `{app, name}` workload:

      config :goodbase, :extra_pgflow_consumers, audio: {:media, :audio}
      config :goodbase, :extra_pgflow_jobs, audio: [Media.Encode]

  The same key also applies to `:extra_pgflow_flows`. Dynamic-only consumers
  still register so the executor starts before they call
  `GoodBase.PgFlow.start_worker(Media.Scan, workload: {:media, :audio})`.
  """

  alias GoodBase.Notifications.{APNs, PushJob}
  alias GoodBase.PgFlow.PluginGroup
  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Manifest, Registration}
  alias GoodBase.Workloads
  alias GoodBase.Workloads.Source
  alias PgFlow.Queries.Pgmq
  alias PgFlow.Signal.Notify

  @behaviour GoodBase.Workloads.Source
  @core {:goodbase, :pgflow}

  @doc """
  Native jobs must use `perform do &__MODULE__.execute_authorized/2 end`.
  Trusted implementations must resolve the job's account and authorize at
  execution time, including for jobs queued before a contract change.
  """
  @spec validate!(Registration.t()) :: :ok
  def validate!(%{kind: :workload, options: %{consumer: job}}) do
    Manifest.validate!(
      Code.ensure_loaded?(job) and function_exported?(job, :execute_authorized, 2) and
        function_exported?(job, :__pgflow_definition__, 0) and
        function_exported?(job, :__pgflow_handler__, 1) and authorized_handler?(job),
      "workload.execute_authorized"
    )

    :ok
  end

  defp authorized_handler?(job) do
    case job.__pgflow_definition__() do
      %PgFlow.Flow.Definition{module: ^job, flow_type: :job, steps: [%{slug: step}]} ->
        job.__pgflow_handler__(step) == (&job.execute_authorized/2)

      _ ->
        false
    end
  end

  @impl true
  def workloads, do: [@core]

  @doc """
  Returns `true` when `PgFlow` is configured for this runtime environment.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    case Application.get_env(:goodbase, PgFlow) do
      opts when is_list(opts) -> Keyword.keyword?(opts)
      _other -> false
    end
  end

  @doc "Returns the full configured inventory for producer validation, or nil when disabled."
  @spec runtime_opts() :: keyword() | nil
  def runtime_opts do
    if enabled?() do
      native = native_jobs()
      options(consumer_keys(native), native, :producer)
    end
  end

  @doc "Configures the producer repo on every enabled node and starts only selected consumers."
  @spec children() :: [{module(), keyword()}]
  def children do
    if enabled?() do
      native = native_jobs()
      selected = Enum.filter(consumer_keys(native), &selected?/1)
      opts = options(selected, native, :worker)
      Application.put_env(:pgflow, :repo, Keyword.fetch!(opts, :repo))

      if selected == [], do: [], else: [{PgFlow, opts}]
    else
      []
    end
  end

  @doc "Whether PgFlow is configured and this registered consumer is selected locally."
  @spec consumer?(Source.key()) :: boolean()
  def consumer?(workload) do
    enabled?() and workload in consumer_keys(native_jobs()) and selected?(workload)
  end

  defp consumers, do: Application.get_env(:goodbase, :extra_pgflow_consumers, [])

  defp consumer_keys(native) do
    legacy = for {_, key} <- consumers(), key not in [nil, false], do: key
    [@core | legacy ++ Enum.map(native, & &1.workload)]
  end

  defp native_jobs, do: native_jobs(Plugins.current())

  defp native_jobs(catalog) do
    singles =
      for row <- Registration.list(catalog, :workload) do
        %{
          module: row.options.consumer,
          workload: {catalog.by_id[row.plugin_id].app, row.options.id},
          kind: :jobs,
          inventory: :jobs,
          limits: []
        }
      end

    entries = singles ++ Map.get(catalog, :pgflow_groups, [])
    GoodBase.Extensions.unique!(Enum.map(entries, & &1.module), :workload_consumer)
    entries
  end

  @doc "Rejects duplicate queues across native groups, standalone jobs and host workers."
  @spec validate_inventory!(Plugins.Catalog.t()) :: :ok
  def validate_inventory!(catalog) do
    native = native_jobs(catalog)

    if native != [] or Registration.list(catalog, :pgflow_group) != [] do
      host =
        if enabled?() do
          opts = options(consumer_keys(native), [], :producer)
          opts[:jobs] ++ opts[:flows]
        else
          []
        end

      modules = Enum.map(native, & &1.module) ++ Enum.uniq(host)
      queues = Enum.map(modules, &PgFlow.Slug.queue_name(&1.__pgflow_definition__().slug))
      GoodBase.Extensions.unique!(queues, :pgflow_queue)

      Manifest.validate!(
        not Enum.any?(host, &package_module?(catalog, &1)),
        "undeclared pgflow_group module"
      )
    end

    :ok
  end

  defp selected?({app, name}), do: Workloads.enabled?(app, name)
  defp selected?(app), do: Workloads.enabled?(app)

  defp options(keys, native, mode) do
    base = Application.fetch_env!(:goodbase, PgFlow)
    user = user_config()
    opts = Keyword.merge(base, user)
    core? = @core in keys

    included = Enum.filter(native, &included?(&1, keys, mode))

    modules = Enum.map(native, & &1.module)

    config =
      for {kind, extra} <- [jobs: :extra_pgflow_jobs, flows: :extra_pgflow_flows], reduce: opts do
        acc ->
          push = if core? and kind == :jobs, do: push_jobs(), else: []
          jobs = for entry <- included, entry.inventory == kind, do: entry.module

          merged =
            merge_modules(
              core? && base[kind],
              push ++ extra_modules(extra, keys) ++ jobs,
              core? && user[kind]
            )

          Keyword.put(acc, kind, Enum.reject(merged, &(&1 in modules and &1 not in jobs)))
      end

    worker_options(config, included)
  end

  defp included?(entry, keys, mode),
    do: entry.workload in keys and (mode == :producer or entry.kind != :dynamic)

  defp worker_options(config, included) do
    limits =
      for entry <- included, entry.limits != [], into: %{}, do: {entry.module, entry.limits}

    workers = Map.take(Keyword.get(config, :worker_options, %{}), config[:jobs] ++ config[:flows])

    if limits == %{} and not Keyword.has_key?(config, :worker_options) do
      config
    else
      Keyword.put(
        config,
        :worker_options,
        Map.merge(workers, limits, fn _, old, new -> Keyword.merge(old, new) end)
      )
    end
  end

  defp push_jobs do
    case APNs.config() do
      {:ok, _} -> [PushJob]
      {:error, :not_found} -> []
    end
  end

  @doc """
  Starts a `PgFlow` worker for `module` and wires PostgreSQL `NOTIFY`
  triggering and worker registration when `signal_strategy: :notify` is active.

  Returns `:disabled` when PgFlow or the `:workload` consumer is disabled,
  `{:ok, pid}` when the worker is started (or already running), or
  `{:error, reason}` on failure.
  """
  @spec start_worker(module(), keyword()) :: {:ok, pid()} | {:error, term()} | :disabled
  def start_worker(module, opts \\ []) when is_atom(module) and is_list(opts) do
    {workload, opts} = Keyword.pop(opts, :workload, @core)

    if consumer?(workload) and allowed_start?(module, workload) do
      start(module, opts)
    else
      :disabled
    end
  end

  defp allowed_start?(module, workload) do
    catalog = Plugins.current()

    case Enum.find(native_jobs(catalog), &(&1.module == module)) do
      %{workload: ^workload, kind: :jobs} = entry ->
        not Map.has_key?(entry, :owner)

      nil ->
        not package_module?(catalog, module)

      _ ->
        false
    end
  end

  defp package_module?(catalog, module) do
    Enum.any?(catalog.by_id, fn {_, plugin} ->
      module in Application.spec(plugin.app, :modules)
    end)
  end

  @doc "Starts only a selected dynamic worker under its admitted owner and group limits."
  @spec start_plugin_worker(String.t(), String.t(), module()) ::
          {:ok, pid()} | {:error, term()} | :disabled
  def start_plugin_worker(owner, group, module) do
    case PluginGroup.current(module) do
      %{owner: ^owner, group: ^group, kind: :dynamic, limits: limits} ->
        if Process.whereis(PgFlow.WorkerSupervisor),
          do: start(module, limits),
          else: {:error, :not_started}

      _ ->
        :disabled
    end
  end

  defp start(module, opts) do
    config = runtime_opts()

    with {:ok, pid} <- normalize_start(PgFlow.start_worker(module, opts)),
         :ok <- listen(config[:signal_strategy], config, module, pid) do
      {:ok, pid}
    end
  catch
    :exit, {:noproc, {GenServer, :call, [server | _]}}
    when server in [PgFlow.WorkerSupervisor, Notify] ->
      {:error, :not_started}
  end

  defp user_config do
    case Application.get_env(:goodbase, __MODULE__, []) do
      opts when is_list(opts) -> if Keyword.keyword?(opts), do: opts, else: []
      _other -> []
    end
  end

  defp extra_modules(key, keys) do
    consumers = consumers()
    entries = Application.get_env(:goodbase, key, [])

    if Keyword.keyword?(entries) do
      for {group, entry} <- entries,
          Keyword.get(consumers, group, @core) in keys,
          module <- normalize_list(entry),
          do: module
    else
      []
    end
  end

  defp merge_modules(base, extra, user) do
    (normalize_list(base) ++ extra ++ normalize_list(user))
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.uniq()
  end

  defp normalize_list(list) when is_list(list), do: list

  defp normalize_list(mod) when is_atom(mod) and not is_boolean(mod) and not is_nil(mod),
    do: [mod]

  defp normalize_list(_other), do: []

  defp normalize_start({:ok, pid}), do: {:ok, pid}
  defp normalize_start({:error, {:already_started, pid}}) when is_pid(pid), do: {:ok, pid}
  defp normalize_start({:error, _reason} = error), do: error

  defp listen(:notify, config, module, pid) do
    slug = Atom.to_string(module.__pgflow_definition__().slug)

    with :ok <-
           Pgmq.enable_notify_insert(
             Keyword.fetch!(config, :repo),
             String.downcase(slug),
             Keyword.get(config, :notify_throttle_ms, Pgmq.default_throttle_ms()),
             trigger: Keyword.get(config, :notify_trigger, Pgmq.default_trigger())
           ) do
      Notify.register_worker(slug, pid)
    end
  end

  defp listen(_strategy, _config, _module, _pid), do: :ok
end
