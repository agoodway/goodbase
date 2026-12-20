defmodule AnalyticsProof do
  @moduledoc false
  alias GoodBase.{Analytics, Hooks, Plugins, Repo, Workloads}
  alias GoodBase.Analytics.{Flows, Identity, IdentityOwner}
  alias GoodBase.AnalyticsWeb.Head
  alias GoodBaseWeb.{Endpoint, PluginEndpoint, RouterRegistry}
  alias Phoenix.HTML.Safe

  @app :goodbase_analytics
  @id "goodbase.analytics"
  @script "/ga/js/good-analytics.js"

  if List.first(System.argv()) == "removed" do
    @compile {:no_warn_undefined,
              [
                Analytics,
                GoodAnalytics,
                GoodAnalytics.Core.Analytics,
                GoodAnalytics.TimeWindow,
                GoodBase.Analytics.Offline,
                GoodBase.AnalyticsWeb.Head,
                Flows,
                Flows.ConnectorDelivery,
                UAInspector
              ]}
  end

  def run(scenario) do
    active = scenario in ["fresh", "upgrade"]
    ^active = Map.has_key?(Plugins.catalog().by_id, @id)
    ^active = is_pid(Process.whereis(IdentityOwner))
    ^active = @app in Workloads.Catalog.list()
    nil = Process.whereis(Analytics.Supervisor)
    :ok = PluginEndpoint.boot!()

    Application.put_env(:goodbase, PgFlow,
      repo: Repo,
      max_concurrency: 10,
      signal_strategy: :polling
    )

    if active do
      {:ok, %{@id => :active}} = Plugins.Host.sync()
      adapter = Application.fetch_env!(:ua_inspector, :downloader_adapter)
      GoodBase.Analytics.Offline = adapter
      {:error, :offline} = adapter.read_remote("https://fixture.invalid")
      path = Application.fetch_env!(:ua_inspector, :database_path)
      "6.5.2" = String.trim(File.read!(Path.join(path, "ua_inspector.release")))
      %{client: %{name: "FixtureBrowser", version: "42"}} = UAInspector.parse("FixtureBrowser/42")
      %{status: 200, resp_body: js} = Endpoint.call(Plug.Test.conn(:get, @script), [])
      ^js = File.read!(Application.app_dir(:good_analytics, "priv/static/js/good-analytics.js"))
      %{status: 302} = Endpoint.call(Plug.Test.conn(:get, "/admin/analytics"), [])

      "9756c11894d18ec67466a8245bf52a90cdac95a9c9be4dd01edbe6b7c2b5f1de" =
        digest(Path.join(path, "client.browsers.yml"))

      workers!()
      restart!()
      ingest!()
    else
      if scenario == "removed", do: false = Code.ensure_loaded?(IdentityOwner)
      handlers!(0)
      [] = PluginEndpoint.early(Plug.Test.conn(:get, @script))
      [] = PluginEndpoint.early(Plug.Test.conn(:post, "/ga/t/event"))
      false = GoodBase.PgFlow.consumer?(@app)
    end

    for profile <- ~w(minimal expanded peer_absent peer_present override_false), into: %{} do
      {profile, observe(profile, active)}
    end
  end

  defp workers! do
    keys = Workloads.Catalog.list()
    Workloads.commit!(Workloads.select!(keys, "goodbase_analytics"))
    [{PgFlow, opts}] = GoodBase.PgFlow.children()
    {:ok, executor} = PgFlow.start_link(opts)

    try do
      :ok = PgFlow.FlowStarter.await_ready(10_000)
      %{active: 4} = DynamicSupervisor.count_children(PgFlow.WorkerSupervisor)

      for flow <- Flows.configured() do
        true = is_pid(PgFlow.WorkerSupervisor.find_worker(flow))
      end
    after
      Supervisor.stop(executor)
    end

    Application.put_env(@app, :flows, [GoodAnalytics.Flows.CreatePartitions])

    try do
      Plugins.with_candidate(Plugins.candidate(), fn ->
        [{PgFlow, subset}] = GoodBase.PgFlow.children()
        [Flows.CreatePartitions] = subset[:flows]
      end)
    after
      Application.delete_env(@app, :flows)
    end

    Workloads.commit!(Workloads.select!(keys, "none"))
    [] = GoodBase.PgFlow.children()
  end

  defp ingest! do
    workspace = Analytics.app_workspace_id()
    window = GoodAnalytics.TimeWindow.trailing(DateTime.add(DateTime.utc_now(), 60), 1, :day)
    before = GoodAnalytics.Core.Analytics.pageviews(workspace, window: window)
    url = "https://fixture.invalid/#{Ecto.UUID.generate()}"

    %{status: 200, resp_body: body} =
      Plug.Test.conn(:post, "/ga/t/event", Jason.encode!(%{event_type: "pageview", url: url}))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("user-agent", "FixtureBrowser/42")
      |> Endpoint.call([])

    %{"status" => "ok"} = Jason.decode!(body)
    1 = Enum.count(GoodAnalytics.list_events(workspace), &(&1.url == url))
    1 = GoodAnalytics.Core.Analytics.pageviews(workspace, window: window) - before
  end

  defp handlers!(count) do
    for event <- [
          [:goodbase, :accounts, :user_registered],
          [:goodbase_web, :user_auth, :logged_in]
        ] do
      ^count = Enum.count(:telemetry.list_handlers(event), &(&1.id == Identity))
    end
  end

  defp restart! do
    handlers!(1)

    for _ <- 1..2 do
      restart_owner!(true)
      old = Process.whereis(IdentityOwner)
      Process.exit(old, :kill)

      true =
        Enum.any?(1..200, fn _ ->
          Process.sleep(20)
          Process.whereis(IdentityOwner) not in [nil, old] and Plugins.Runtime.ready?()
        end)

      handlers!(1)
    end
  end

  defp restart_owner!(enabled) do
    [{id, _, _, _}] = Supervisor.which_children(Plugins.Runtime)
    :ok = Supervisor.terminate_child(Plugins.Runtime, id)
    handlers!(0)
    Application.put_env(@app, Identity, enabled: enabled)
    {:ok, _} = Supervisor.restart_child(Plugins.Runtime, id)
    true = Plugins.Runtime.ready?()
    handlers!(if(enabled, do: 1, else: 0))
  end

  defp observe(profile, active) do
    keys = Workloads.Catalog.list()
    selector = if active and profile != "override_false", do: to_string(@app), else: "none"
    selected = Workloads.select!(keys, selector)
    Workloads.commit!(selected)

    if active do
      restart_owner!(profile not in ~w(expanded peer_present peer_absent))

      if profile == "override_false",
        do: Application.put_env(:goodbase_web, :root_head, analytics: false)
    end

    routes =
      for kind <- [:browser_router, :admin_router, :public_router],
          row <- RouterRegistry.registrations(kind),
          row.plugin_id == @id,
          route <- row.options.module.__routes__(),
          do: "#{String.upcase(to_string(route.verb))}/#{route.path}/-"

    hooks =
      Hooks.runtime().catalog.definitions
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "analytics."))
      |> Enum.sort()

    permissions =
      for {feature, entries} <- GoodBase.Authorization.Catalog.grouped(),
          Application.get_application(feature) == @app,
          p <- entries,
          do: p.name

    slots =
      for {key, _} <- PluginEndpoint.components(:root_head),
          key == "analytics",
          do: "root_head/#{key}"

    mounted = slots != []

    %{status: 200, resp_body: html, resp_cookies: cookies} =
      Endpoint.call(Plug.Test.conn(:get, "/"), [])

    ^active = Map.has_key?(cookies, "_ga_anon")
    true = length(:binary.matches(html, @script)) == length(slots)

    checks =
      if active do
        checks(profile, keys, mounted) |> indexed("route", routes) |> indexed("hook", hooks)
      else
        %{startup: "absent", registered: @app in Application.fetch_env!(:goodbase, :active_apps)}
      end

    %{
      suffix: "analytics",
      profile: profile,
      assertions: checks,
      routes: Enum.sort(routes),
      hooks: hooks,
      permissions: Enum.sort(permissions),
      selected_keys: Enum.map(selected, &to_string/1),
      consumers: consumers(),
      assets: slots,
      migrations: migrations(active)
    }
  end

  defp consumers do
    for {PgFlow, opts} <- GoodBase.PgFlow.children(),
        flow <- opts[:flows],
        Application.get_application(flow) == @app do
      limit = PgFlow.WorkerOptions.resolve(opts, flow, []).max_concurrency
      "#{@app}/#{flow.__pgflow_slug__()}/#{limit}"
    end
    |> Enum.sort()
  end

  defp checks(profile, keys, mounted) do
    apps =
      if profile == "peer_present",
        do: "goodbase,goodbase_web,consumer,goodbase_issues",
        else: "goodbase,goodbase_web,consumer"

    System.put_env("GOODBASE_APPS", apps)
    config = Config.Reader.read!("config/config.exs", env: :prod, target: :host)

    html =
      Head.script(%{current_scope: nil})
      |> Safe.to_iodata()
      |> IO.iodata_to_binary()

    opts = GoodBase.PgFlow.runtime_opts()
    adapters = Flows.configured()
    ^adapters = Enum.filter(opts[:flows], &(&1 in adapters))
    # C1 counts producer modules owned by the app. The adapters wrap
    # GoodAnalytics producers and preserve their original queue identities.
    sources =
      Enum.map(opts[:flows], fn mod -> if mod in adapters, do: mod.source(), else: mod end)

    producers = Enum.filter(opts[:jobs] ++ sources, &(Application.get_application(&1) == @app))

    attempt = fn ->
      Flows.ConnectorDelivery.execute_authorized_deliver(
        %{"dispatch_id" => Ecto.UUID.generate()},
        %{}
      )
    end

    if GoodBase.PgFlow.consumer?(@app) do
      %{"status" => "not_found"} = attempt.()
    else
      "PgFlow plugin authority unavailable" = denied(attempt)
    end

    %{
      startup: "validated",
      script: html =~ @script,
      mounted: mounted,
      identity:
        is_pid(Process.whereis(IdentityOwner)) and
          Enum.any?(
            :telemetry.list_handlers([:goodbase, :accounts, :user_registered]),
            &(&1.id == Identity)
          ),
      ua: Application.fetch_env!(:ua_inspector, :remote_release),
      peer: :goodbase_issues in config[:goodbase][:active_apps],
      producer: Enum.map_join(producers, ",", & &1.__pgflow_slug__()),
      invalid_selector: failure(fn -> Workloads.select!(keys, "goodbase_analytics:missing") end)
    }
  end

  defp denied(fun) do
    fun.()
  rescue
    e in RuntimeError -> e.message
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
File.write!(output, Jason.encode!(AnalyticsProof.run(scenario)))
