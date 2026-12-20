defmodule RuntimeProof do
  @moduledoc false
  alias GoodBase.{Plugins, Repo, Runtime, Workloads}
  alias GoodBase.Runtime.{Diagnostics, Identity, Local, Production}
  alias GoodBase.Runtime.Observation.{Emitter, Store}
  alias GoodBaseWeb.PluginEndpoint
  alias GoodBaseWeb.Plugs.EndpointPlugs
  alias Phoenix.HTML.Safe

  @app :goodbase_runtime
  @id "goodbase.runtime"
  @path "/api/v1/runtime/production/nodes/sample/observations"

  if List.first(System.argv()) == "removed" do
    @compile {:no_warn_undefined,
              [
                Runtime,
                Runtime.Application,
                Runtime.IncidentSink,
                Production.Operator,
                Diagnostics,
                Identity,
                Local,
                Store
              ]}
  end

  def run(scenario) do
    active = scenario in ~w(peer fresh upgrade)
    ^active = Map.has_key?(Plugins.catalog().by_id, @id)
    ^active = is_pid(Process.whereis(Runtime.Supervisor))
    false = @app in Application.fetch_env!(:goodbase, :active_apps)
    if scenario == "removed", do: false = Code.ensure_loaded?(Runtime.Plugin)
    Application.put_env(:goodbase, PgFlow, repo: Repo, max_concurrency: 10)
    :ok = PluginEndpoint.boot!()
    ^active = ingress?()

    if active do
      {:ok, %{@id => :active}} = Plugins.Host.sync()

      %{status: 404, halted: true} =
        conn = GoodBaseWeb.Endpoint.call(Plug.Test.conn(:get, @path), [])

      ["no-store"] = Plug.Conn.get_resp_header(conn, "cache-control")
    end

    if scenario == "peer" do
      true = is_pid(Process.whereis(GoodBase.Issues.Supervisor))
      [local: sink] = Application.fetch_env!(@app, :extra_runtime_incident_sinks)

      Production.Collector.Callback =
        Application.fetch_env!(:goodbase_issues, :trusted_failure_provider)

      true = Code.ensure_loaded?(sink)
      true = Runtime.IncidentSink.available?(sink)
      :unavailable = sink.capabilities(%{account_id: Ecto.UUID.generate(), deployment: "fixture"})
      observe("peer_present", true, development!())
    else
      head = active and development!()

      for profile <- ~w(minimal expanded peer_absent peer_present override_false), into: %{} do
        {profile, profile_row(profile, active, head)}
      end
    end
  end

  defp profile_row("peer_present", true, _) do
    System.fetch_env!("PACKAGE_PEER_REPORT") |> File.read!() |> Jason.decode!()
  end

  defp profile_row(profile, active, head), do: observe(profile, active, head)

  defp ingress? do
    {GoodBase.RuntimeWeb.Ingress, []} in EndpointPlugs.configured_plugs()
  end

  defp host(env) do
    Config.Reader.read!("config/user_app.exs", env: env, target: :host)[@app]
  end

  defp development! do
    :test = Local.environment()
    [] = Supervisor.which_children(Runtime.Supervisor)
    Application.put_env(@app, :local_enabled, true)
    [] = Runtime.Application.children()
    dev = host(:dev)
    Application.put_env(@app, :environment, Keyword.fetch!(dev, :environment))
    Application.put_env(@app, Diagnostics, Keyword.fetch!(dev, Diagnostics))
    "build_" <> _ = Diagnostics.build_id()

    true =
      Map.has_key?(Diagnostics.source_options()[:source_entries], GoodBaseWeb.AccountSettingsLive)

    head =
      Plugins.with_candidate(Plugins.candidate(), fn ->
        [{"runtime", component}] = PluginEndpoint.components(:root_head)
        component
      end)

    tree = Plugins.Runtime.Web
    [{id, _, _, _}] = Supervisor.which_children(tree)

    for _ <- 1..2 do
      :ok = Supervisor.terminate_child(tree, id)
      [] = handlers()
      {:ok, _} = Supervisor.restart_child(tree, id)
      true = Plugins.Runtime.ready?()
      recorder!(head)
    end

    :ok = Supervisor.terminate_child(tree, id)
    [] = handlers()
    Application.put_env(@app, :local_enabled, false)
    Application.put_env(@app, :environment, Keyword.fetch!(host(:prod), :environment))
    production!(tree, id)
    false = Local.build?()
    {:error, :disabled} = Identity.current()
    true
  end

  defp recorder!(head) do
    {:ok, identity} = Identity.current()
    [_] = handlers()
    html = head.(%{__changed__: nil}) |> Safe.to_iodata() |> IO.iodata_to_binary()
    true = String.contains?(html, "gb.runtime.tab")
    {:ok, _} = Runtime.request("observe.status", %{}, budget_ms: 1000)
    before = Store.checkpoint().latest_seq

    %{status: 404} = GoodBaseWeb.Endpoint.call(Plug.Test.conn(:get, "/webhooks/in/probe"), [])
    eventually(fn -> recorded_request?(before) end)
    Process.exit(Process.whereis(Emitter), :kill)

    eventually(fn ->
      with {:ok, next} <- Identity.current(), true <- next.runtime_id != identity.runtime_id do
        length(handlers()) == 1 and is_pid(Process.whereis(Runtime.Observation.Views))
      else
        _ -> false
      end
    end)
  end

  defp recorded_request?(before) do
    %{epoch: epoch, latest_seq: latest} = Store.checkpoint()
    {:ok, batch} = Store.scan(%{epoch: epoch, after_seq: before, through_seq: latest, limit: 100})
    Enum.any?(batch.rows, &(&1.payload["kind"] == "http.request"))
  end

  defp production!(tree, id) do
    deployment = Ecto.UUID.generate()
    account = Repo.insert!(%GoodBase.Accounts.Account{name: "Runtime fixture", slug: deployment})

    policy = [
      enabled: true,
      deployment: deployment,
      policy_version: 1,
      accounts: [%{id: account.id, readers: [], rules: []}]
    ]

    {:ok, :applied} = Production.Operator.provision(policy, :absent)
    Application.put_env(@app, Production, policy)

    Application.put_env(@app, Production.Release,
      trusted_tls: true,
      release_id: "fixture",
      cursor_key: :crypto.strong_rand_bytes(32)
    )

    {:ok, _} = Supervisor.restart_child(tree, id)
    eventually(fn -> is_pid(Process.whereis(Production.Reads)) end)
    true = is_pid(Process.whereis(Production.Collector))
    [_] = collector_handlers()
    %{status: 403, halted: true} = GoodBaseWeb.Endpoint.call(Plug.Test.conn(:get, @path), [])
    :ok = Supervisor.terminate_child(tree, id)
    eventually(fn -> is_nil(Process.whereis(Production.Collector)) end)
    [] = collector_handlers()
    Application.delete_env(@app, Production)
    {:ok, _} = Supervisor.restart_child(tree, id)
  end

  defp eventually(fun) do
    true =
      Enum.any?(1..150, fn _ ->
        Process.sleep(20)
        fun.()
      end)
  end

  defp collector_handlers do
    Enum.filter(
      :telemetry.list_handlers([:goodbase, :repo, :query]),
      &(&1.id == Production.Collector)
    )
  end

  defp handlers,
    do:
      Enum.filter(
        :telemetry.list_handlers([:phoenix, :endpoint, :start]),
        &(&1.id == {Emitter, :http})
      )

  defp observe(profile, active, head) do
    keys = Workloads.Catalog.list()
    false = Enum.any?(keys, &(&1 == @app or match?({@app, _}, &1)))
    selected = Workloads.select!(keys, "none")
    Workloads.commit!(selected)
    opts = GoodBase.PgFlow.runtime_opts()

    [] =
      jobs = Enum.filter(opts[:jobs] ++ opts[:flows], &(Application.get_application(&1) == @app))

    routes =
      for r <- GoodBaseWeb.ApiRouter.routes(),
          Application.get_application(r.plug) == @app,
          do:
            "#{String.upcase(to_string(r.verb))}/#{r.path}/#{OpenApiSpex.Operation.from_route(r).operationId}"

    permissions =
      for {feature, entries} <- GoodBase.Authorization.Catalog.grouped(),
          Application.get_application(feature) == @app,
          p <- entries,
          do: p.name

    assets = for {"runtime", _} <- PluginEndpoint.components(:root_head), do: "root_head/runtime"

    hooks =
      GoodBase.Hooks.runtime().catalog.definitions
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "runtime."))

    checks =
      if active do
        Application.put_env(@app, Production,
          enabled: profile in ~w(expanded peer_absent peer_present)
        )

        if profile == "override_false",
          do: Application.put_env(:goodbase_web, :pre_parser_plugs, runtime: false)

        checks = %{
          startup: "validated",
          producer: Enum.map_join(jobs, ",", & &1.__pgflow_slug__()),
          peer: is_pid(Process.whereis(GoodBase.Issues.Supervisor)),
          invalid_selector: invalid(keys),
          development_head: head,
          history: Application.fetch_env!(@app, :history_enabled),
          production: length(Runtime.Application.children()),
          ingress: ingress?(),
          sinks: length(Application.get_env(@app, :extra_runtime_incident_sinks, []))
        }

        Enum.reduce(Enum.with_index(routes), checks, fn {r, i}, acc ->
          Map.put(acc, "route.#{i}", r)
        end)
      else
        %{startup: "absent", registered: @app in Application.fetch_env!(:goodbase, :active_apps)}
      end

    %{
      suffix: "runtime",
      profile: profile,
      assertions: checks,
      routes: Enum.sort(routes),
      permissions: Enum.sort(permissions),
      hooks: hooks,
      assets: assets,
      selected_keys: MapSet.to_list(selected),
      consumers: jobs,
      migrations: migrations(active)
    }
  end

  defp invalid(keys) do
    Workloads.select!(keys, "goodbase_runtime:missing")
    raise "unexpected selector"
  rescue
    e in ArgumentError -> inspect(e.__struct__)
  end

  defp migrations(false), do: []

  defp migrations(true) do
    versions = Ecto.Migrator.migrated_versions(Repo)

    for file <- Path.wildcard(Application.app_dir(@app, "priv/repo/migrations/*.exs")) do
      {version, _} = Integer.parse(Path.basename(file))
      true = version in versions
      digest = Base.encode16(:crypto.hash(:sha256, File.read!(file)), case: :lower)
      "GoodBase.Repo/#{version}/#{digest}"
    end
  end
end

[scenario, output] = System.argv()
File.write!(output, Jason.encode!(RuntimeProof.run(scenario)))
