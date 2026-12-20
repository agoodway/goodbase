defmodule RealtimeProof do
  @moduledoc false
  alias GoodBase.{Hooks, Plugins, Realtime, Repo, Workloads}
  alias GoodBase.Realtime.{CDCDestination, Limits}
  alias GoodBaseWeb.AppChannel

  @app :goodbase_realtime
  @id "goodbase.realtime"

  if List.first(System.argv()) == "removed" do
    @compile {:no_warn_undefined, [Realtime, Limits, CDCDestination]}
  end

  def run(scenario) do
    active = scenario in ~w(fresh upgrade peer)
    peer = scenario == "peer"
    ^peer = :goodbase_cdc in Application.fetch_env!(:goodbase, :active_apps)
    ^active = Map.has_key?(Plugins.catalog().by_id, @id)
    ^active = is_pid(Process.whereis(Limits))
    ^active = AppChannel.channel_module("changes") == Realtime.ChangesChannel
    if scenario == "removed", do: false = Code.ensure_loaded?(Realtime)
    Application.put_env(:goodbase, PgFlow, repo: Repo, max_concurrency: 10)

    if active do
      {:ok, %{@id => :active}} = Plugins.Host.sync()
      rows = Plugins.catalog().by_id[@id].registrations
      [:channel, :hook_source, :runtime] = Enum.sort(Enum.map(rows, & &1.kind))
      [] = Path.wildcard(Application.app_dir(@app, "priv/**/*"))
      lifecycle!()
      channel!(peer)
    else
      nil = AppChannel.channel_module("changes")
    end

    profiles(peer, active)
  end

  defp profiles(true, true), do: observe("peer_present", true)

  defp profiles(false, active) do
    Map.new(~w(minimal expanded peer_absent peer_present override_false), fn profile ->
      {profile, report(profile, active)}
    end)
  end

  defp report("peer_present", true) do
    System.fetch_env!("PACKAGE_PEER_REPORT") |> File.read!() |> Jason.decode!()
  end

  defp report(profile, active), do: observe(profile, active)

  defp lifecycle! do
    tree = Plugins.Runtime
    [{{@id, "limits", _} = id, _, _, _}] = Supervisor.which_children(tree)

    for _ <- 1..2 do
      :ok = Supervisor.terminate_child(tree, id)
      nil = Process.whereis(Limits)
      false = Plugins.Runtime.ready?()
      {:ok, _} = Supervisor.restart_child(tree, id)
      true = Plugins.Runtime.ready?()
      pid = Process.whereis(Limits)
      Process.exit(pid, :kill)
      wait_restart(pid, 100)
      true = Plugins.Runtime.ready?()
    end
  end

  defp wait_restart(_, 0), do: raise("limits failed to recover")

  defp wait_restart(old, n) do
    case Process.whereis(Limits) do
      pid when is_pid(pid) and pid != old ->
        :ok

      _ ->
        Process.sleep(10)
        wait_restart(old, n - 1)
    end
  end

  defp channel!(peer) do
    Application.put_env(@app, :max_topics, 1)

    Application.put_env(@app, :resources,
      members: [
        audience: :account,
        permission: "members:view",
        sources: [[stream: "main", table: "public.members", operations: [:update]]]
      ]
    )

    before = Ecto.Migrator.migrated_versions(Repo)

    if peer do
      dir = Application.app_dir(:goodbase_cdc, "priv/repo/migrations")
      [version] = Ecto.Migrator.run(Repo, dir, :up, step: 1, log: false)
      Code.require_file("channel.exs", __DIR__)
      :ok = Ecto.Migrator.down(Repo, version, GoodBase.CDC.Install, log: false)
    else
      Code.require_file("channel.exs", __DIR__)
    end

    ^before = Ecto.Migrator.migrated_versions(Repo)
  end

  defp observe(profile, active) do
    if profile == "override_false",
      do: Application.put_env(:goodbase, :extra_hook_sources, realtime: false)

    runtime = Hooks.build_runtime!()

    hooks =
      runtime.catalog.definitions
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "realtime."))

    keys = Workloads.Catalog.list(runtime.plugins)
    [] = Enum.filter(keys, &(&1 == @app or match?({@app, _}, &1)))
    selected = Workloads.select!(keys, "none")
    Workloads.commit!(selected)
    [] = GoodBase.PgFlow.children()

    jobs =
      for job <- GoodBase.PgFlow.runtime_opts()[:jobs],
          Application.get_application(job) == @app,
          do: job

    [] = jobs

    checks =
      if active do
        checks(profile, keys, jobs)
      else
        %{startup: "absent", registered: @app in Application.fetch_env!(:goodbase, :active_apps)}
      end

    assertions =
      Enum.reduce(Enum.with_index(hooks), checks, fn {hook, i}, acc ->
        Map.put(acc, "hook.#{i}", hook)
      end)

    %{
      suffix: "realtime",
      profile: profile,
      assertions: assertions,
      hooks: hooks,
      selected_keys: MapSet.to_list(selected),
      consumers: [],
      routes: [],
      assets: [],
      migrations: [],
      permissions: []
    }
  end

  defp checks(profile, keys, jobs) do
    expanded = profile in ~w(expanded peer_absent peer_present)

    Application.put_env(
      @app,
      :resources,
      if(expanded, do: [accounts: [audience: :account, permission: "members:view"]], else: [])
    )

    if expanded,
      do: Application.put_env(@app, :max_topics, 1),
      else: Application.delete_env(@app, :max_topics)

    :ok = Realtime.validate!()
    identity = {:oauth, profile}
    :ok = Limits.admit(identity)
    second = Limits.admit(identity)
    count = length(Realtime.resources())
    Application.put_env(@app, :resources, bad: [audience: :invalid])

    %{
      startup: "validated",
      peer: :goodbase_cdc in Application.fetch_env!(:goodbase, :active_apps),
      producer: Enum.map_join(jobs, ",", & &1.__pgflow_slug__()),
      invalid_selector: failure(fn -> Workloads.select!(keys, "goodbase_realtime:missing") end),
      second_join: to_string(second),
      resources: count,
      topic: Realtime.topic("example", "accounts"),
      invalid: failure(&Realtime.validate!/0),
      recovery: to_string(CDCDestination.recovery())
    }
  end

  defp failure(fun) do
    fun.()
    raise "invalid input accepted"
  rescue
    e in [ArgumentError, MatchError, KeyError] -> inspect(e.__struct__)
  end
end

[scenario, output] = System.argv()
File.write!(output, Jason.encode!(RealtimeProof.run(scenario)))
