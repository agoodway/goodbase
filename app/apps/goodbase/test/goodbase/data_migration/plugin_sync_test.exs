defmodule GoodBase.DataMigration.PluginSyncTest do
  use GoodBase.DataCase, async: false
  import GoodBase.AccountsFixtures
  alias GoodBase.DataMigration.Consumers.PluginSync
  alias GoodBase.DataMigration.{Context, PluginSource, Runner, Store}
  alias GoodBase.Plugins
  alias GoodBase.Plugins.{Activation, Catalog, Host}
  alias GoodBase.Plugins.Store, as: Bindings
  alias GoodBase.TestEnv

  @id "acme.sync"
  @other "acme.other"
  @cap "receive_events"

  setup do
    # Committed by other suites: the failover test, or a product's test_helper that installs its plugins.
    Repo.query!("UPDATE plugin_installations SET status='removed'")

    :ok
  end

  defp catalog(modes) do
    entry = %{
      contract_id: "v1",
      settings_version: 1,
      capabilities: [@cap],
      settings: %{"count" => %{type: :integer, required: false}},
      secret_slots: %{},
      dependencies: %{},
      overrides: %{},
      workers: %{},
      surface: %{permissions: [], operations: %{}, missing: %{}},
      live: []
    }

    %Catalog{
      order: Enum.map(modes, &elem(&1, 0)),
      by_id:
        Map.new(modes, fn {id, mode} ->
          {id,
           %{
             id: id,
             activation: mode,
             registrations: [],
             app: :goodbase,
             version: to_string(Application.spec(:goodbase, :vsn)),
             schema: nil
           }}
        end),
      activation: Map.new(modes, fn {id, _} -> {id, entry} end)
    }
  end

  defp sync(modes), do: Plugins.with_candidate(catalog(modes), fn -> Host.reconcile() end)
  def configuration(id), do: Process.get(id, :default)
  def conflict?(account, _), do: account == Process.get(:conflict)

  test "release task rebuilds the empty candidate and retires the final plugin" do
    assert {:ok, %{plugins: %{}}} = PluginSync.reconcile()
    assert {:ok, %{plugins: %{@id => :active}}} = sync([{@id, :installation}])

    assert {:ok, %{plugins: %{@id => :removed}}} =
             Task.async(fn -> PluginSync.reconcile() end) |> Task.await()

    assert Bindings.installation(@id).status == :removed
  end

  test "scoped modes, unchanged retry and reversion" do
    for {mode, revision} <- [managed: 1, managed: 1, account: 2, managed: 3] do
      assert {:ok, %{plugins: %{@id => :scoped}}} = sync([{@id, mode}])
      assert %{revision: ^revision, mode: ^mode} = Host.installation(@id)
    end
  end

  test "interruption preserves settings and completed work, replay repairs same-generation drift" do
    TestEnv.put_env_on_exit(:goodbase, Plugins, host_configuration: __MODULE__)
    account = account_fixture().id
    modes = [{@other, :installation}, {@id, :installation}]

    Process.put(@id, %{
      contract_id: "v1",
      settings_version: 1,
      capabilities: [@cap],
      settings: %{"count" => 3},
      secret_refs: %{}
    })

    assert {:ok, _} = sync(modes)
    healthy = Bindings.get(account, @other)
    Process.put(@id, :invalid)
    assert {:error, %{plugins: %{@other => :active, @id => :interrupted}}} = sync(modes)
    Process.delete(@id)
    assert {:ok, _} = sync(modes)
    assert healthy == Bindings.get(account, @other)
    row = Bindings.get(account, @id)
    assert row.settings == %{"count" => 3}
    Repo.update!(Ecto.Changeset.change(row, settings: %{}))
    assert {:ok, _} = sync(modes)
    assert Bindings.get(account, @id).settings == row.settings
    assert Bindings.installation(@id).generation == row.source_generation
  end

  test "conflicts are counted without account identifiers and healthy projections commit" do
    TestEnv.put_env_on_exit(:goodbase, Activation, rules: __MODULE__)
    account = account_fixture().id
    other = account_fixture().id
    Process.put(:conflict, account)

    candidate =
      put_in(catalog([{@id, :installation}]).activation[@id].overrides, %{@cap => "test.override"})

    Plugins.with_candidate(candidate, fn ->
      assert {:error, %{repairs: %{@id => %{conflicts: 1}}} = report} = Host.reconcile()
      refute inspect(report) =~ account
      assert Bindings.get(other, @id).enabled
      Process.delete(:conflict)
      assert {:ok, _} = Host.reconcile()
      assert Bindings.get(account, @id).enabled
    end)
  end

  test "runner returns a local partial report only for executed phases" do
    TestEnv.put_env_on_exit(:goodbase, :extra_data_migrations,
      plugin_sync: {"goodbase.plugin_sync", PluginSync}
    )

    assert {:ok, _} = sync([{@id, :managed}])
    plan = PluginSource.build!(Plugins.Deployment.catalog!())
    intent = intent(plan.digest)
    {:ok, _} = Store.begin_deploy(intent)
    phase = fn -> Runner.run_phase(:post_deploy, intent) end

    assert {{:ok, %{completed: 1}}, {:ok, %{plugins: %{@id => :removed}}}} =
             PluginSync.with_report(phase)

    assert {{:ok, %{completed: 1}}, nil} = PluginSync.with_report(phase)
  end

  test "a superseded claim cannot remove a plugin" do
    assert {:ok, _} = sync([{@id, :managed}])
    d = PluginSync.__data_migration__()
    assert %{phase: :post_deploy, mode: :reconcile, policy: :per_release} = d

    i = intent(d.checksum)
    {:ok, _} = Store.begin_deploy(i)
    {:ok, r} = Store.ensure_run(d, i)
    {:ok, c} = Store.claim(r.id, :release, i)
    ctx = %Context{claim: c, run: r, definition: d, intent: i}
    {:ok, _} = Store.begin_deploy(%{i | generation: 2, deployment_id: "two"})
    assert {:error, %{plugins: %{@id => :stale_deployment}}} = PluginSync.reconcile(ctx)
    assert Host.installation(@id).status == :scoped
  end

  test "another connection holding installation authority is retryable" do
    opts =
      Keyword.take(Repo.config(), [
        :hostname,
        :port,
        :username,
        :password,
        :database,
        :socket_dir,
        :ssl
      ])

    {:ok, conn} = Postgrex.start_link(opts)

    Postgrex.transaction(conn, fn db ->
      Postgrex.query!(
        db,
        "SELECT pg_advisory_xact_lock(hashtextextended('goodbase:installations',0))",
        []
      )

      assert {:retry, %{plugins: %{@id => :busy}}} = sync([{@id, :installation}])
    end)

    GenServer.stop(conn)
  end

  test "a lost claim before projection leaves the installation committed for retry" do
    account = account_fixture().id

    Plugins.with_candidate(catalog([{@id, :installation}]), fn ->
      fence = fn operation ->
        if Process.put(:claimed, true), do: {:error, :stale_claim}, else: Repo.transact(operation)
      end

      assert {:error, %{plugins: %{@id => :active}, repairs: %{@id => %{status: :failed}}}} =
               Host.reconcile(fence)

      refute Bindings.get(account, @id).enabled
      installation = Bindings.installation(@id)
      assert {:ok, %{repairs: %{@id => %{status: :ok}}}} = Host.reconcile()
      assert installation == Bindings.installation(@id)
      assert Bindings.get(account, @id).source_generation == installation.generation
    end)
  end

  test "permanent failures outrank contention and stale retries are bounded" do
    TestEnv.put_env_on_exit(:goodbase, Plugins, host_configuration: __MODULE__)
    Process.put(@id, :invalid)
    candidate = catalog([{@other, :managed}, {@id, :installation}])

    Plugins.with_candidate(candidate, fn ->
      transaction = fn fun ->
        n = Process.get(:attempt, 0)
        Process.put(:attempt, n + 1)
        if n < 3, do: {:error, :stale}, else: Repo.transact(fun)
      end

      assert {:error, %{plugins: %{@other => :stale, @id => :blocked}}} =
               Host.reconcile(transaction)

      assert Process.get(:attempt) == 4
    end)
  end

  test "re-projecting an already in-sync account binding does not bump revision or revoke leases" do
    account = account_fixture().id

    Plugins.with_candidate(catalog([{@id, :installation}]), fn ->
      assert {:ok, _} = Host.reconcile()
      before = Bindings.get(account, @id)

      assert {:ok, %{repairs: %{@id => %{status: :ok, repaired: 0}}}} = Host.reconcile()
      assert Bindings.get(account, @id).revision == before.revision
      assert Bindings.get(account, @id).generation == before.generation
    end)
  end

  test "postdeploy resume retries a previously failed per-release PluginSync run" do
    TestEnv.put_env_on_exit(:goodbase, :extra_data_migrations,
      plugin_sync: {"goodbase.plugin_sync", PluginSync}
    )

    plan = PluginSource.build!(Plugins.Deployment.catalog!())
    i = intent(plan.digest)
    {:ok, _} = Store.begin_deploy(i)
    {:ok, r} = Store.ensure_run(PluginSync.__data_migration__(), i)
    {:ok, c} = Store.claim(r.id, :release, i)
    {:ok, _} = Store.checkpoint(c, {:error, :plugin_sync_failed})
    assert Repo.reload!(r).status == :failed
    assert {:ok, %{completed: 1, pending: 0}} = Runner.run_phase(:post_deploy, i)
    assert Repo.reload!(r).status == :completed
  end

  defp intent(digest) do
    %{
      environment: "test",
      generation: 1,
      deployment_id: "one",
      digest: "sha256:" <> digest,
      plugin_fingerprint: digest,
      build_id: "one",
      plan_digest: digest
    }
  end
end
