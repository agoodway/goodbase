defmodule WebhookReport do
  import ExUnit.Assertions

  @compile {:no_warn_undefined,
            [WebhookProof, GoodBase.Webhooks.Catalog, GoodBase.Webhooks.Signature]}
  alias GoodBase.{Plugins, Repo, Workloads}
  alias GoodBase.Plugins.{Registration, Runtime}
  alias GoodBaseWeb.WebhookReceiver
  @app :goodbase_webhooks
  @id "goodbase.webhooks"
  @profiles ~w(minimal expanded peer_absent peer_present override_false)

  def run("peer", output) do
    assert is_pid(Process.whereis(GoodBase.Routines.Supervisor))
    Code.require_file("delivery.exs", __DIR__)
    WebhookProof.prepare()
    File.write!(output, Jason.encode!(observe("peer_present")))
  end

  def run(scenario, output) do
    active = scenario in ~w(fresh upgrade)
    assert Map.has_key?(Plugins.catalog().by_id, @id) == active
    assert Code.ensure_loaded?(GoodBase.Webhooks.Plugin) == (scenario != "removed")

    rows =
      if active do
        Code.require_file("delivery.exs", __DIR__)
        missing_owners()
        WebhookProof.run(fn -> profiles(true) end)
      else
        refute WebhookReceiver.plug()
        refute Plugins.Catalog.validators()[:inbound_webhooks]
        refute Application.get_env(:goodbase, :plugin_impact_providers, [])[:inbound_webhooks]
        refute Process.whereis(GoodBase.Webhooks.Supervisor)
        refute Process.whereis(GoodBase.Webhooks.Workers)
        refute @app in Workloads.Catalog.list()
        conn = Plug.Test.conn(:post, "/webhooks/in/missing", "{}")
        assert WebhookReceiver.call(conn, []).status == 404
        profiles(false)
      end

    File.write!(output, Jason.encode!(rows))
  end

  defp missing_owners do
    for {app, key} <- [
          goodbase: :extra_plugin_validators,
          goodbase: :plugin_impact_providers,
          goodbase_web: :webhook_receiver_plug
        ] do
      saved = Application.fetch_env!(app, key)

      try do
        Application.delete_env(app, key)

        assert_raise ArgumentError,
                     "goodbase.webhooks.registrations callback failed",
                     &Plugins.candidate/0
      after
        Application.put_env(app, key, saved)
      end
    end
  end

  defp profiles(active) do
    for profile <- @profiles, into: %{} do
      row =
        cond do
          not active ->
            absent()

          profile == "peer_present" ->
            System.fetch_env!("PACKAGE_PEER_REPORT") |> File.read!() |> Jason.decode!()

          true ->
            observe(profile)
        end

      {profile,
       Map.merge(row, inventory(Plugins.catalog()))
       |> Map.merge(%{profile: profile, suffix: "webhooks"})}
    end
  end

  defp inventory(catalog) do
    kinds = [
      routes: [:browser_router, :admin_router, :public_router, :api_router],
      permissions: [:permission_feature],
      hooks: [:hook_source, :hook_provider],
      assets: [:assets, :root_head, :root_body]
    ]

    for {field, types} <- kinds, into: %{} do
      entries =
        for type <- types,
            row <- Registration.list(catalog, type),
            row.plugin_id == @id,
            do: row.key

      assert entries == []
      {field, entries}
    end
  end

  defp absent do
    keys = Enum.filter(Workloads.Catalog.list(), &(&1 == @app))
    groups = Enum.filter(Plugins.catalog().pgflow_groups, &(&1.owner == @id))
    assert groups == []

    %{
      selected_keys: keys,
      consumers: groups,
      migrations: [],
      assertions: %{
        startup: "absent",
        registered: @app in Application.fetch_env!(:goodbase, :active_apps)
      }
    }
  end

  defp observe(profile) do
    saved =
      for {app, key} <- [
            goodbase: :extra_plugin_validators,
            goodbase: :workload_selector,
            goodbase_webhooks: GoodBase.Webhooks
          ],
          do: {app, key, Application.get_env(app, key)}

    try do
      configure(profile)
      candidate = Plugins.candidate()
      Plugins.with_candidate(candidate, fn -> measure(candidate) end)
    after
      for {app, key, value} <- saved, do: Application.put_env(app, key, value)
    end
  end

  defp configure(profile) do
    if profile in ~w(expanded peer_present peer_absent) do
      Application.put_env(@app, GoodBase.Webhooks, sources: [GoodBase.Webhooks.Example])
    end

    if profile == "override_false" do
      Application.put_env(:goodbase, :extra_plugin_validators, inbound_webhooks: false)
    end

    selector = if profile == "override_false", do: "none", else: Atom.to_string(@app)
    Application.put_env(:goodbase, :workload_selector, selector)
  end

  defp measure(candidate) do
    alias GoodBase.Webhooks.{Catalog, Signature}
    key = "whsec_" <> Base.encode64("synthetic")
    signed = Signature.header([key], "event", 123, "{}")

    invalid =
      assert_raise ArgumentError, fn ->
        Workloads.select!(Workloads.Catalog.list(candidate), "goodbase_webhooks:missing")
      end

    selected = candidate.selected_workloads

    dynamic =
      for g <- candidate.pgflow_groups, g.owner == @id and g.kind == :dynamic, do: g.module

    inventory =
      Enum.filter(
        GoodBase.PgFlow.runtime_opts()[:jobs],
        &(Application.get_application(&1) == @app)
      )

    assert Enum.sort(dynamic) == Enum.sort(inventory)
    assert length(dynamic) == 4

    consumers =
      for workload <- selected, job <- dynamic do
        %{lifecycle: :running, max_concurrency: limit} = PgFlow.WorkerSupervisor.check_worker(job)
        "#{workload}/#{job.__pgflow_slug__()}/#{limit}"
      end

    children =
      Enum.count(candidate.lifecycle, fn {_, policy} ->
        Runtime.selected?(candidate, policy)
      end)

    checks = %{
      startup: "validated",
      children: children,
      verified: Signature.verify(signed, key, "event", 123, "{}"),
      sources: length(Catalog.sources()),
      peer: is_pid(Process.whereis(GoodBase.Routines.Supervisor)),
      invalid_selector: inspect(invalid.__struct__),
      producer: Enum.map_join(inventory -- dynamic, ",", & &1.__pgflow_slug__())
    }

    %{
      selected_keys: Enum.map(selected, &to_string/1),
      consumers: Enum.sort(consumers),
      migrations: migrations(),
      assertions: checks
    }
  end

  defp migrations do
    versions = Repo.query!("SELECT version FROM public.schema_migrations").rows

    for file <- Path.wildcard(Application.app_dir(@app, "priv/repo/migrations/*.exs")) do
      {version, _} = Integer.parse(Path.basename(file))
      assert [version] in versions
      hash = :crypto.hash(:sha256, File.read!(file)) |> Base.encode16(case: :lower)
      "GoodBase.Repo/#{version}/#{hash}"
    end
  end
end

[scenario, output] = System.argv()
WebhookReport.run(scenario, output)
