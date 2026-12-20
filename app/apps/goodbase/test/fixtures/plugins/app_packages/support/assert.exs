defmodule SupportProof do
  @moduledoc false
  import ExUnit.Assertions
  alias GoodBase.Accounts.Scope
  alias GoodBase.{Hooks, Plugins, Repo, Support, Workloads}
  alias GoodBase.Plugins.{Host, Runtime}
  alias GoodBase.Support.Reminders.{DeliverJob, SweepJob, Workers}
  alias GoodBaseWeb.{Endpoint, PluginEndpoint, RouterRegistry}
  alias PgFlow.WorkerSupervisor

  @id "goodbase.support"
  @app :goodbase_support
  @workload "goodbase_support:reminders"
  @jobs [SweepJob, DeliverJob]

  if hd(System.argv()) == "removed" do
    @compile {:no_warn_undefined, [DeliverJob, SweepJob, Support.Session]}
  end

  def run(scenario) do
    active = scenario in ~w(peer fresh upgrade)
    assert active == Map.has_key?(Plugins.catalog().by_id, @id)
    assert active == is_pid(Process.whereis(Support.Supervisor))
    assert active == is_pid(Process.whereis(Workers))
    assert Code.ensure_loaded?(Support.Plugin) == (scenario != "removed")
    assert active == is_pid(Process.whereis(Support.ResponderTaskSupervisor))
    assert active == is_pid(Process.whereis(Support.ResponderRegistry))
    assert handlers() == if(active, do: 1, else: 0)
    peer = is_pid(Process.whereis(GoodBase.Agent.Application))
    assert peer == (scenario == "peer")
    check_catalog(active)

    if active do
      opts = Application.fetch_env!(:goodbase, Repo)
      Application.put_env(:goodbase, Repo, Keyword.put(opts, :pool, DBConnection.ConnectionPool))
      :ok = Supervisor.terminate_child(GoodBase.Supervisor, Repo)
      {:ok, _} = Supervisor.restart_child(GoodBase.Supervisor, Repo)
      assert {:ok, %{@id => :active}} = Host.sync()
      await(fn -> Enum.all?(@jobs, &WorkerSupervisor.find_worker/1) end)
      restart!()
    else
      refute {:goodbase_support, :reminders} in Workloads.Catalog.list()
      refute Enum.any?(Plugins.catalog().pgflow_groups, &(&1.owner == @id))
    end

    reports(scenario, active)
  end

  defp check_catalog(active) do
    assert active == Support.MCP.AdminTools in GoodBase.MCP.admin_components()
    assert active == Support.EmailTemplates in GoodBase.EmailTemplates.Catalog.sources()
    assert active == Support.Notifications in GoodBase.Notifications.Catalog.sources()
    assert active == Support.FeatureFlagSource in GoodBase.FeatureFlags.Catalog.sources()

    for mod <- [Support.Storage.Screenshots, Support.Storage.Attachments] do
      assert active == mod in GoodBase.Storage.Catalog.uploaders()
    end

    if active do
      assert {:ok, _} = GoodBase.EmailTemplates.Catalog.fetch("support:admin_alert")
      assert {:ok, _} = GoodBase.Notifications.Catalog.fetch("support:ticket_replied")
      Application.put_env(@app, :bot_feature_flag, "fixture_bot")
      assert {:ok, _} = GoodBase.FeatureFlags.Catalog.fetch("fixture_bot")
      Application.delete_env(@app, :bot_feature_flag)
    end

    for {kind, path} <- [
          admin_router: "/admin/support",
          browser_router: "/dashboard/accounts/demo/support"
        ] do
      assert active ==
               !!RouterRegistry.lookup(Plugins.catalog(), kind, Plug.Test.conn(:get, path))
    end
  end

  defp reports("peer", true), do: observe("peer_present", true)

  defp reports(_, active) do
    rows =
      for profile <- ~w(minimal expanded peer_absent peer_present override_false), into: %{} do
        row =
          if active and profile == "peer_present" do
            System.fetch_env!("PACKAGE_PEER_REPORT") |> File.read!() |> Jason.decode!()
          else
            observe(profile, active)
          end

        {profile, row}
      end

    if active, do: revoke!()
    rows
  end

  defp handlers do
    Enum.count(
      :telemetry.list_handlers([:goodbase_web, :user_auth, :logged_in]),
      &(&1.id == "goodbase-support-login-merge")
    )
  end

  defp restart! do
    for _ <- 1..2 do
      id =
        Enum.find_value(Supervisor.which_children(Runtime), fn
          {{@id, "support", _} = id, _, _, _} -> id
          _ -> nil
        end)

      :ok = Supervisor.terminate_child(Runtime, id)
      assert handlers() == 0
      {:ok, _} = Supervisor.restart_child(Runtime, id)
      assert handlers() == 1
      old = Process.whereis(Support.Identity)
      Process.exit(old, :kill)
      await(fn -> Process.whereis(Support.Identity) not in [nil, old] and Runtime.ready?() end)
      assert handlers() == 1

      assert Enum.count(GoodBase.DebugLog.Registry.capture(), &(&1 == [@app, :message, :created])) ==
               1
    end
  end

  defp await(check) do
    assert Enum.any?(1..200, fn _ ->
             Process.sleep(50)
             !!check.()
           end)
  end

  defp revoke! do
    Workloads.commit!(Workloads.select!(Workloads.Catalog.list(), @workload))
    await(fn -> Enum.all?(@jobs, &WorkerSupervisor.find_worker/1) end)
    assert %{queued: 0} = SweepJob.perform(%{}, %{})

    assert %{status: "skipped"} =
             DeliverJob.perform(%{"reminder_id" => Ecto.UUID.generate()}, %{})

    admin = Scope.for_user(GoodBase.AccountsFixtures.superadmin_fixture())

    session =
      Repo.insert!(
        struct!(Support.Session,
          short_code: Support.Session.generate_short_code(),
          visitor_token_hash: :crypto.strong_rand_bytes(32)
        )
      )

    message =
      Repo.insert!(
        struct!(Support.Message, session_id: session.id, sender_type: :customer, body: "fixture")
      )

    reminder =
      Repo.insert!(
        struct!(Support.UnansweredReminder, session_id: session.id, anchor_message_id: message.id)
      )

    input = %{"reminder_id" => reminder.id}
    assert {:ok, _} = PgFlow.enqueue_at(DeliverJob, input, DateTime.add(DateTime.utc_now(), 600))
    assert {:ok, _} = Host.disable(admin, @id, Host.installation(@id).revision)

    for {job, payload} <- [{DeliverJob, input}, {SweepJob, %{}}] do
      assert_raise RuntimeError, "PgFlow plugin authority unavailable", fn ->
        job.perform(payload, %{})
      end

      assert :disabled = GoodBase.PgFlow.start_plugin_worker(@id, "support", job)
    end

    assert %{state: :queued, attempt_count: 0, claim_token: nil} = Repo.reload!(reminder)
    await(fn -> Enum.all?(@jobs, &is_nil(WorkerSupervisor.find_worker(&1))) end)
    IO.puts("Revoked queued reminder remained unclaimed and both consumers stopped")
  end

  defp observe(profile, active) do
    keys = Workloads.Catalog.list()
    selector = if active and profile != "override_false", do: @workload, else: "none"
    selected = Workloads.select!(keys, selector)
    Workloads.commit!(selected)

    if active, do: configure(profile)
    {routes, slots, hooks, permissions} = inventory()
    {consumers, producer} = workers(active, selected)
    conn = Endpoint.call(Plug.Test.conn(:get, "/"), [])
    assert conn.status == 200
    assert active == Map.has_key?(conn.resp_cookies, "_goodbase_support_visitor")
    widget = String.contains?(conn.resp_body, ~s(id="support-widget-launcher"))
    assert widget == (slots != [])

    checks =
      if active do
        checks(keys, selected, producer, slots)
        |> indexed("route", routes)
        |> indexed("hook", hooks)
      else
        %{startup: "absent", registered: @app in Application.fetch_env!(:goodbase, :active_apps)}
      end

    %{
      suffix: "support",
      profile: profile,
      assertions: checks,
      routes: Enum.sort(routes),
      hooks: hooks,
      permissions: Enum.sort(permissions),
      selected_keys: Enum.sort(for {app, name} <- selected, do: "#{app}:#{name}"),
      consumers: Enum.sort(consumers),
      assets: slots,
      migrations: migrations(active)
    }
  end

  defp configure(profile) do
    if profile == "override_false",
      do: Application.put_env(:goodbase_web, :root_body, support_widget: false)

    Application.put_env(
      @app,
      :unanswered_reminder_minutes,
      if(profile in ~w(expanded peer_present peer_absent), do: 2, else: 10)
    )
  end

  defp inventory do
    routes =
      for kind <- [:browser_router, :admin_router],
          row <- RouterRegistry.registrations(kind),
          row.plugin_id == @id,
          route <- row.options.module.__routes__(),
          do: "#{String.upcase(to_string(route.verb))}/#{route.path}/-"

    slots =
      for {key, _} <- PluginEndpoint.components(:root_body),
          key == "support_widget",
          do: "root_body/#{key}"

    hooks =
      Hooks.runtime().catalog.definitions
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "support."))
      |> Enum.sort()

    permissions =
      for {feature, entries} <- GoodBase.Authorization.Catalog.grouped(),
          Application.get_application(feature) == @app,
          p <- entries,
          do: p.name

    {routes, slots, hooks, permissions}
  end

  defp workers(active, selected) do
    dynamic =
      for entry <- Plugins.catalog().pgflow_groups,
          entry.owner == @id,
          entry.kind == :dynamic,
          do: entry.module

    jobs =
      for job <- (GoodBase.PgFlow.runtime_opts() || [])[:jobs] || [],
          Application.get_application(job) == @app,
          do: job

    assert Enum.sort(dynamic) == Enum.sort(jobs)
    if active, do: assert(Enum.sort(dynamic) == Enum.sort(@jobs))

    if active and MapSet.size(selected) == 0 do
      await(fn -> Enum.all?(@jobs, &is_nil(WorkerSupervisor.find_worker(&1))) end)
    end

    consumers =
      for {app, key} <- selected, job <- dynamic do
        %{lifecycle: :running, max_concurrency: limit} = WorkerSupervisor.check_worker(job)
        "#{app}:#{key}/#{job.__pgflow_slug__()}/#{limit}"
      end

    {consumers, Enum.map_join(jobs -- dynamic, ",", & &1.__pgflow_slug__())}
  end

  defp checks(keys, selected, producer, slots) do
    invalid =
      assert_raise ArgumentError, fn ->
        Workloads.select!(keys, "goodbase_support:missing")
      end

    reminders =
      Enum.count(Plugins.catalog().lifecycle, fn {{owner, key}, policy} ->
        owner == @id and key == "reminders" and
          Runtime.selected?(%{selected_workloads: selected}, policy)
      end)

    %{
      startup: "validated",
      producer: producer,
      peer: is_pid(Process.whereis(GoodBase.Agent.Application)),
      invalid_selector: inspect(invalid.__struct__),
      reminders: reminders,
      minutes: Application.fetch_env!(@app, :unanswered_reminder_minutes),
      bot: Application.fetch_env!(@app, :bot_enabled),
      widget: slots != []
    }
  end

  defp indexed(checks, name, items) do
    Enum.reduce(Enum.with_index(items), checks, fn {item, index}, acc ->
      Map.put(acc, "#{name}.#{index}", item)
    end)
  end

  defp migrations(false), do: []

  defp migrations(true) do
    versions = Ecto.Migrator.migrated_versions(Repo)

    for path <- Path.wildcard(Application.app_dir(@app, "priv/repo/migrations/*.exs")) do
      {version, _} = Integer.parse(Path.basename(path))
      assert version in versions
      digest = Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)
      "GoodBase.Repo/#{version}/#{digest}"
    end
  end
end

[scenario, output] = System.argv()
File.write!(output, Jason.encode!(SupportProof.run(scenario)))
