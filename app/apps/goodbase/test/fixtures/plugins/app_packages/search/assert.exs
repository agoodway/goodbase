if List.first(System.argv()) != "removed" do
  defmodule SearchProof.Embedding do
    @moduledoc false
    def embedding_model(opts), do: opts[:model]
    def generate(terms, _), do: Enum.map(terms, fn _ -> Pgvector.new([0.0, 1.0]) end)
  end
end

defmodule SearchProof do
  @moduledoc false
  alias GoodBase.{Hooks, Plugins, Repo, Search, Workloads}
  alias GoodBase.Search.{Indexing, Metrics, Vectors}
  alias GoodBaseWeb.{CommandPalette, RouterRegistry}
  alias PgFlow.WorkerSupervisor

  @app :goodbase_search
  @id "goodbase.search"
  @tree Plugins.Runtime.Web
  @compile {:no_warn_undefined, SearchProof.Exercise}
  if List.first(System.argv()) == "removed" do
    @compile {:no_warn_undefined,
              [Search.Catalog, Search.Limits, Indexing.Target, Vectors.Model, Vectors.Job]}
  end

  def run(scenario) do
    active = scenario in ~w(fresh upgrade peer)
    ^active = Map.has_key?(Plugins.catalog().by_id, @id)
    ^active = is_pid(Process.whereis(Search.Tasks))
    ^active = GoodBase.SearchWeb.Palette in CommandPalette.providers()
    if scenario == "removed", do: false = Code.ensure_loaded?(Search.Plugin)
    if scenario == "peer", do: true = is_pid(Process.whereis(GoodBase.Agent.Application))
    enable_flow()

    if active, do: lifecycle!()
    if scenario == "peer", do: observe("peer_present", true), else: profiles(active)
  end

  defp lifecycle! do
    {:ok, %{@id => :active}} = Plugins.Host.sync()
    restart!()
    restart!()
    old = Process.whereis(Search.Supervisor)
    Process.exit(old, :kill)

    true =
      Enum.any?(1..200, fn _ ->
        Process.sleep(25)
        Process.whereis(Search.Supervisor) not in [nil, old] and Plugins.Runtime.ready?()
      end)

    metrics!()
    keys = Workloads.Catalog.list()
    Workloads.commit!(Workloads.select!(keys, "goodbase_search:vectors"))

    executor(fn ->
      restart!()
      nil = WorkerSupervisor.find_worker(Vectors.Job)
    end)
  end

  defp profiles(active) do
    for profile <- ~w(minimal expanded peer_absent peer_present override_false), into: %{} do
      row =
        if active and profile == "peer_present" do
          System.fetch_env!("PACKAGE_PEER_REPORT") |> File.read!() |> Jason.decode!()
        else
          observe(profile, active)
        end

      if active and profile == "expanded" do
        Code.require_file(
          "../../../../../../goodbase_search/test/fixtures/package/exercise.exs",
          __DIR__
        )

        SearchProof.Exercise.run(&restart!/0)
      end

      {profile, row}
    end
  end

  def enable_flow do
    Application.put_env(:goodbase, PgFlow,
      repo: Repo,
      max_concurrency: 10,
      signal_strategy: :polling
    )
  end

  def executor(fun) do
    [{PgFlow, opts}] = GoodBase.PgFlow.children()
    {:ok, pid} = PgFlow.start_link(opts)

    try do
      :ok = PgFlow.FlowStarter.await_ready(10_000)
      fun.()
    after
      Supervisor.stop(pid)
    end
  end

  defp restart! do
    [{id, _, _, _}] = Supervisor.which_children(@tree)
    :ok = Supervisor.terminate_child(@tree, id)
    nil = Process.whereis(Search.Tasks)
    {:ok, _} = Supervisor.restart_child(@tree, id)
    true = Plugins.Runtime.ready?()
    metrics!()
  end

  defp metrics! do
    1 = Enum.count(GoodBaseWeb.Telemetry.registered_metrics(), &(&1 == Metrics))

    for kind <- ~w(index retry query embedding coverage status storage)a do
      1 =
        Enum.count(
          GoodBase.DebugLog.Registry.capture(),
          &(&1 == [:goodbase, :search, kind, :stop])
        )
    end
  end

  defp observe(profile, active) do
    keys = Workloads.Catalog.list()
    owned = for {@app, name} <- keys, do: "#{@app}:#{name}"

    selected = select(keys, owned, profile)
    routes = routes()

    hooks =
      for {key, handlers} <- Hooks.runtime().catalog.handlers,
          handler <- handlers,
          handler.id == "search.palette",
          do: "#{key}/#{handler.id}"

    permissions =
      for {feature, entries} <- GoodBase.Authorization.Catalog.grouped(),
          Application.get_application(feature) == @app,
          p <- entries,
          do: p.name

    checks =
      if active do
        checks(profile, keys) |> indexed("route", routes) |> indexed("hook", hooks)
      else
        [] = owned
        %{startup: "absent", registered: @app in Application.fetch_env!(:goodbase, :active_apps)}
      end

    %{
      suffix: "search",
      profile: profile,
      assertions: checks,
      routes: Enum.sort(routes),
      hooks: hooks,
      permissions: Enum.sort(permissions),
      selected_keys: Enum.sort(for {app, key} <- selected, do: "#{app}:#{key}"),
      consumers: consumers(active, selected),
      assets: assets(active),
      migrations: migrations(active)
    }
  end

  defp select(keys, owned, profile) do
    chosen =
      case profile do
        "minimal" -> Enum.take(owned, 1)
        "peer_absent" -> Enum.take(owned, -1)
        "override_false" -> []
        _ -> owned
      end

    selector = if chosen == [], do: "none", else: Enum.join(chosen, ",")
    selected = Workloads.select!(keys, selector)
    Workloads.commit!(selected)

    selected
  end

  defp routes do
    for kind <- [:admin_router, :api_router],
        row <- RouterRegistry.registrations(kind),
        row.plugin_id == @id,
        route <- row.options.module.__routes__() do
      operation =
        if kind == :api_router,
          do: OpenApiSpex.Operation.from_route(route).operationId,
          else: "-"

      "#{String.upcase(to_string(route.verb))}/#{route.path}/#{operation}"
    end
  end

  defp checks(profile, keys) do
    expanded = profile in ~w(expanded peer_absent peer_present)

    if expanded do
      Application.put_env(@app, :limits, suggest_max: 12)

      Application.put_env(@app, :embedding_models, %{
        "local" => [
          model: "local",
          dimensions: 2,
          cutoff: 0.5,
          external: false,
          provider: SearchProof.Embedding
        ]
      })
    else
      Application.delete_env(@app, :limits)
      Application.delete_env(@app, :embedding_models)
    end

    if profile == "override_false",
      do: Application.put_env(:goodbase_web, :extra_command_palette_providers, search: false)

    Search.Catalog.validate!()
    inventory = for row <- Plugins.catalog().pgflow_groups, row.owner == @id, do: row

    jobs =
      for mod <- GoodBase.PgFlow.runtime_opts()[:jobs],
          Application.get_application(mod) == @app,
          do: mod

    true = Enum.sort(jobs) == Enum.sort([Indexing.Job, Vectors.Job])
    static = jobs -- for row <- inventory, row.kind == :dynamic, do: row.module

    %{
      startup: "validated",
      peer: is_pid(Process.whereis(GoodBase.Agent.Application)),
      producer: Enum.map_join(static, ",", & &1.__pgflow_slug__()),
      invalid_selector: failure(fn -> Workloads.select!(keys, "goodbase_search:missing") end),
      check_task: Code.ensure_loaded?(Mix.Tasks.Goodbase.Search.Check),
      vector_migrations:
        length(Path.wildcard(Application.app_dir(@app, "priv/vector_migrations/*.exs"))),
      limit: Search.Limits.get(:suggest_max),
      model: match?({:ok, _}, Vectors.Model.config("local")),
      async: length(Indexing.Target.async()),
      palette: GoodBase.SearchWeb.Palette in CommandPalette.providers()
    }
  end

  defp consumers(false, _), do: []

  defp consumers(true, selected) do
    if MapSet.size(selected) == 0 do
      [] = GoodBase.PgFlow.children()
    else
      executor(&workers/0)
    end
  end

  defp workers do
    restart!()
    nil = WorkerSupervisor.find_worker(Indexing.Job)

    for row <- Plugins.catalog().pgflow_groups,
        row.owner == @id,
        worker = WorkerSupervisor.check_worker(row.module),
        worker != nil do
      {app, key} = row.workload
      "#{app}:#{key}/#{row.module.__pgflow_slug__()}/#{worker.max_concurrency}"
    end
  end

  defp indexed(checks, name, items) do
    Enum.reduce(Enum.with_index(items), checks, fn {item, index}, acc ->
      Map.put(acc, "#{name}.#{index}", item)
    end)
  end

  defp failure(fun) do
    fun.()
    raise "invalid input accepted"
  rescue
    e in [ArgumentError, MatchError, KeyError] -> inspect(e.__struct__)
  end

  defp assets(false), do: []

  defp assets(true) do
    root = Application.app_dir(@app)

    for file <- Path.wildcard(Path.join(root, "priv/static/**/*")),
        File.regular?(file),
        do: "#{Path.relative_to(file, root)}/#{digest(file)}"
  end

  defp migrations(false), do: []

  defp migrations(true) do
    versions = Ecto.Migrator.migrated_versions(Repo)

    for file <- Path.wildcard(Application.app_dir(@app, "priv/repo/migrations/*.exs")) do
      {version, _} = Integer.parse(Path.basename(file))
      true = version in versions
      "GoodBase.Repo/#{version}/#{digest(file)}"
    end
  end

  defp digest(path), do: Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)
end

[scenario, output] = System.argv()
File.write!(output, Jason.encode!(SearchProof.run(scenario)))
