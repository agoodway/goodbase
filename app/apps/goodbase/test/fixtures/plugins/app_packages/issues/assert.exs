defmodule IssuesProof do
  @moduledoc false
  alias GoodBase.{Issues, Plugins, Repo, Settings, Workloads}
  alias GoodBase.Issues.{CloudIPBlocker, Config, IncidentSink, Retention, TelemetryCapture}
  alias GoodBaseWeb.{Endpoint, PluginEndpoint, RouterRegistry, Telemetry}

  if hd(System.argv()) == "removed" do
    @compile {:no_warn_undefined,
              [
                Issues.Supervisor,
                CloudIPBlocker,
                CloudIPBlocker.Store,
                Config,
                IncidentSink,
                TelemetryCapture
              ]}
  end

  @app :goodbase_issues
  @id "goodbase.issues"

  def run(scenario) do
    active = scenario in ~w(peer fresh upgrade)
    ^active = Map.has_key?(Plugins.catalog().by_id, @id)
    ^active = is_pid(Process.whereis(Issues.Supervisor))
    ^active = Issues.SettingsSource in Settings.Catalog.sources()
    ^active = Issues.Metrics in Telemetry.registered_metrics()

    ^active =
      not is_nil(
        RouterRegistry.lookup(
          Plugins.catalog(),
          :admin_router,
          Plug.Test.conn(:get, "/admin/errors")
        )
      )

    Application.put_env(:goodbase, PgFlow, repo: Repo, max_concurrency: 10)

    if active do
      {:ok, %{@id => :active}} = Plugins.Host.sync()
      verify_web!()
      restart!()

      Application.put_all_env(
        goodbase_issues: [
          api_url: "https://cloud.invalid",
          api_key: "fixture",
          project_id: "fixture",
          req_options: [plug: &__MODULE__.cloud/1],
          cloud_ip_blocker: [enabled: true]
        ]
      )
    else
      if scenario == "removed", do: false = Code.ensure_loaded?(Issues.Plugin)
      [] = PluginEndpoint.early(Plug.Test.conn(:post, "/gi/errors"))
      [] = PluginEndpoint.early(Plug.Test.conn(:get, "/gi/js/reporter.js"))
      [] = Enum.filter(Workloads.Catalog.list(), &match?({@app, _}, &1))
      {:error, _} = :logger.get_handler_config(:goodbase_issues_logger_handler)
    end

    reports(scenario, active)
  end

  defp reports("peer", true) do
    true = is_pid(Process.whereis(GoodBase.Runtime.Supervisor))

    GoodBase.Runtime.Production.Collector.Callback =
      Application.fetch_env!(@app, :trusted_failure_provider)

    IncidentSink =
      Application.fetch_env!(:goodbase_runtime, :extra_runtime_incident_sinks)[:local]

    observe("peer_present", true)
  end

  defp reports(_, active) do
    for profile <- ~w(peer_absent minimal expanded override_false peer_present), into: %{} do
      row =
        if active and profile == "peer_present" do
          System.fetch_env!("PACKAGE_PEER_REPORT") |> File.read!() |> Jason.decode!()
        else
          observe(profile, active)
        end

      {profile, row}
    end
  end

  def cloud(%{request_path: "/api/v1/cloud-ip-ranges/sync-state"} = conn),
    do: Req.Test.json(conn, %{data: %{id: "fixture"}})

  def cloud(%{request_path: "/api/v1/cloud-ip-ranges"} = conn),
    do: Req.Test.json(conn, %{data: [%{cidr: "192.0.2.0/24"}], meta: %{total_pages: 1}})

  defp verify_web! do
    %{status: 302} = Endpoint.call(Plug.Test.conn(:get, "/admin/errors"), [])
    %{status: 200, resp_body: js} = Endpoint.call(Plug.Test.conn(:get, "/gi/js/reporter.js"), [])
    ^js = File.read!(Application.app_dir(@app, "priv/static/js/reporter.js"))

    [_] = PluginEndpoint.early(Plug.Test.conn(:post, "/gi/errors/report"))

    for enabled <- [false, true] do
      Application.put_env(@app, :browser_enabled, enabled)
      ^enabled = Settings.get("issues:browser_enabled")

      %{status: 200, resp_body: html} = Endpoint.call(Plug.Test.conn(:get, "/"), [])
      ^enabled = String.contains?(html, "/gi/js/reporter.js")
      ^enabled = String.contains?(html, "/gi/errors")
    end
  end

  defp restart! do
    tree = Plugins.Runtime.Web

    for _ <- 1..2 do
      [{id, _, _, _}] = Supervisor.which_children(tree)
      :ok = Supervisor.terminate_child(tree, id)
      handlers!(0)
      {:ok, _} = Supervisor.restart_child(tree, id)
      true = Plugins.Runtime.ready?()
      handlers!(1)
      old = Process.whereis(TelemetryCapture)
      Process.exit(old, :kill)

      true =
        Enum.any?(1..100, fn _ ->
          Process.sleep(20)

          Process.whereis(TelemetryCapture) not in [nil, old] and
            is_map(:sys.get_state(TelemetryCapture))
        end)

      handlers!(1)
      1 = Enum.count(Telemetry.registered_metrics(), &(&1 == Issues.Metrics))
    end
  end

  defp handlers!(count) do
    for event <- TelemetryCapture.events() do
      ^count =
        Enum.count(
          :telemetry.list_handlers(event),
          &(&1.id == "goodbase-issues-telemetry-capture")
        )
    end

    ^count = Enum.count(:logger.get_handler_ids(), &(&1 == :goodbase_issues_logger_handler))
  end

  defp selector(false, _), do: "none"
  defp selector(_, "override_false"), do: "none"
  defp selector(_, "minimal"), do: "goodbase_issues:cloud_ip_blocker"
  defp selector(_, "peer_absent"), do: "goodbase_issues:retention"
  defp selector(_, _), do: "goodbase_issues"

  defp observe(profile, active) do
    keys = Workloads.Catalog.list()

    selected = Workloads.select!(keys, selector(active, profile))
    Workloads.commit!(selected)

    routes =
      for row <- RouterRegistry.registrations(:admin_router),
          row.plugin_id == @id,
          route <- row.options.module.__routes__(),
          do: "#{String.upcase(to_string(route.verb))}/#{route.path}/-"

    slots =
      for {key, _} <- PluginEndpoint.components(:root_head),
          key == "issues_browser_reporter",
          do: "root_head/#{key}"

    permissions =
      for {feature, entries} <- GoodBase.Authorization.Catalog.grouped(),
          Application.get_application(feature) == @app,
          p <- entries,
          do: p.name

    hooks =
      GoodBase.Hooks.runtime().catalog.definitions
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "issues."))
      |> Enum.sort()

    opts = GoodBase.PgFlow.runtime_opts()

    jobs =
      for job <- opts[:jobs] ++ opts[:flows], Application.get_application(job) == @app, do: job

    consumers =
      for {PgFlow, opts} <- GoodBase.PgFlow.children(),
          job <- opts[:jobs] ++ opts[:flows],
          job in jobs,
          do: job.__pgflow_slug__()

    checks =
      if active do
        Enum.reduce(Enum.with_index(routes), checks(profile, keys, jobs), fn {route, i}, acc ->
          Map.put(acc, "route.#{i}", route)
        end)
      else
        %{startup: "absent", registered: @app in Application.fetch_env!(:goodbase, :active_apps)}
      end

    %{
      suffix: "issues",
      profile: profile,
      assertions: checks,
      routes: Enum.sort(routes),
      hooks: hooks,
      permissions: Enum.sort(permissions),
      selected_keys: Enum.sort(for {app, name} <- selected, do: "#{app}:#{name}"),
      consumers: Enum.sort(consumers),
      assets: Enum.sort(slots ++ assets(active)),
      migrations: migrations(active)
    }
  end

  defp checks(profile, keys, jobs) do
    Application.put_env(
      @app,
      :retention_days,
      if(profile in ~w(minimal override_false), do: 30, else: 7)
    )

    Application.put_env(@app, :cloud_enabled, profile != "override_false")
    :ok = Issues.Supervisor.sync()
    retention = Workloads.enabled?(@app, :retention)
    blocker = Workloads.enabled?(@app, :cloud_ip_blocker)
    ^retention = is_pid(Process.whereis(Retention))
    ^blocker = is_pid(Process.whereis(CloudIPBlocker))

    if blocker do
      {:ok, %{snapshot_id: "fixture", range_count: 1}} = CloudIPBlocker.fetch_now()
      true = CloudIPBlocker.Store.lookup({192, 0, 2, 3})
      false = CloudIPBlocker.Store.lookup({198, 51, 100, 1})
    end

    if retention, do: incident!()

    %{
      startup: "validated",
      peer: :goodbase_runtime in Application.fetch_env!(:goodbase, :active_apps),
      producer: Enum.map_join(jobs, ",", & &1.__pgflow_slug__()),
      invalid_selector: failure(fn -> Workloads.select!(keys, "goodbase_issues:missing") end),
      retention_days: Config.retention_days(),
      cloud: Config.cloud_enabled?(),
      retention: retention,
      blocker: blocker
    }
  end

  defp incident! do
    tenant = %{deployment: "fixture", account_id: Ecto.UUID.generate()}

    request = %{
      incident_id: Ecto.UUID.generate(),
      rule_id: "save-v1",
      triggered_at: DateTime.utc_now(),
      target: {:local_performance, "save"}
    }

    attach = fn -> Repo.transaction(fn -> IncidentSink.attach(tenant, request) end) end
    {:ok, {:linked, id}} = attach.()
    {:ok, {:linked, ^id}} = attach.()

    %{num_rows: 1} =
      Repo.query!(
        "UPDATE issues_occurrences SET inserted_at = now() - interval '45 days' WHERE account_id = $1",
        [Ecto.UUID.dump!(tenant.account_id)]
      )

    send(Retention, :run)
    :sys.get_state(Retention)
    nil = Repo.get(Issues.Occurrence, id)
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
File.write!(output, Jason.encode!(IssuesProof.run(scenario)))
