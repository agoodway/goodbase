defmodule GoodBase.PgFlow.PluginGroupTest do
  use GoodBase.DataCase, async: false

  import GoodBase.AccountsFixtures

  alias GoodBase.Authorization.AccountUserRole
  alias GoodBase.{Hooks, Plugins, TestEnv, Workloads}
  alias GoodBase.PgFlow, as: Executor
  alias GoodBase.PgFlow.PluginGroup
  alias GoodBase.Plugins.{Installation, Installed, Store}
  alias GoodBase.Workloads.Catalog

  @core {:goodbase, :pgflow}
  @key {:media_fixture, :audio}
  @id "media.fixture"

  defmodule Sweep do
    use PgFlow.Job
    use PluginGroup
    @job queue: :media_sweep
    perform do
      &__MODULE__.execute_authorized/2
    end

    defp execute(:job, input, _), do: input
  end

  defmodule AccountJob do
    use PgFlow.Job
    use PluginGroup
    @job queue: :media_account
    perform :deliver do
      &__MODULE__.execute_authorized/2
    end

    def authority(:job, input, _), do: Process.get({:authority, input})
    defp execute(:job, input, _), do: input
  end

  defmodule Transcode do
    use PgFlow.Flow
    use PluginGroup, steps: [:read, :write]
    @flow queue: :media_transcode
    step :read do
      &__MODULE__.execute_authorized_read/2
    end

    step :write, depends_on: [:read] do
      &__MODULE__.execute_authorized_write/2
    end

    def authority(_, input, _), do: Process.get({:authority, input})
    defp execute(step, input, _), do: {step, input}
  end

  defmodule Unchecked do
    use PgFlow.Job
    @job queue: :unchecked
    perform do
      &__MODULE__.execute_authorized/2
    end

    def execute_authorized(input, _), do: input
  end

  defmodule Inline do
    use PgFlow.Flow
    use PluginGroup, steps: [:first, :second]
    @flow queue: :unchecked_flow
    step :first do
      &__MODULE__.execute_authorized_first/2
    end

    step :second do
      fn input, _ -> input end
    end

    defp execute(_, input, _), do: input
  end

  defmodule AgentGroup do
    def definitions, do: %{jobs: [{Sweep, [scope: :installation]}], flows: [], dynamic: []}
  end

  defmodule RecordingGroup do
    def definitions, do: %{jobs: [], flows: [{Transcode, [scope: :account]}], dynamic: []}
  end

  def workloads do
    send(self(), :workloads)
    Process.get(:keys, [@key])
  end

  def definitions do
    send(self(), :definitions)
    Process.get(:definitions, %{jobs: [], flows: [], dynamic: []})
  end

  setup do
    load(:media_fixture, [__MODULE__, Sweep, AccountJob, Transcode, Unchecked, Inline])

    TestEnv.put_env_on_exit(:pgflow, :repo, Repo)
    TestEnv.put_env_on_exit(:goodbase, :extra_workloads, goodbase: Executor)
    TestEnv.put_env_on_exit(:goodbase, :extra_pgflow_jobs, [])
    TestEnv.put_env_on_exit(:goodbase, :extra_pgflow_flows, [])
    TestEnv.put_env_on_exit(:goodbase, :extra_pgflow_consumers, [])
    # A product's own jobs and flows, from config/user_app.exs.
    TestEnv.put_env_on_exit(:goodbase, Executor, [])
    TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: GoodBase.Repo)
    TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new([@key]))
    :ok
  end

  defp load(app, modules) do
    :ok = :application.load({:application, app, [vsn: ~c"1.0.0", modules: modules]})
    on_exit(fn -> Application.unload(app) end)
  end

  def manifest do
    %{
      "id" => @id,
      "version" => "1.0.0",
      "format" => 1,
      "host_api" => "~> 1.0",
      "requires" => [],
      "services" => [],
      "schema" => nil,
      "handlers" => []
    }
  end

  def handle(_, _, _, _), do: :ok

  def registrations do
    [
      %{key: "source", kind: :workload_source, capability: nil, options: %{module: __MODULE__}},
      %{
        kind: :pgflow_group,
        key: "media",
        capability: nil,
        options: %{module: __MODULE__, workload: Process.get(:workload)}
      }
    ]
  end

  defp record do
    %{
      id: @id,
      app: :media_fixture,
      entry: __MODULE__,
      activation: :installation,
      grants: [],
      allowed_kinds: [:workload_source, :pgflow_group]
    }
  end

  defp candidate(key \\ @key) do
    Process.put(:workload, key)
    catalog = Plugins.Catalog.build!([record()], %Hooks.Catalog{})
    Catalog.resolve!(%{catalog | activation: Installed.build!(catalog)})
  end

  test "host admission resolves the native inventory before applying the selector" do
    TestEnv.put_env_on_exit(:goodbase, :extra_plugins, media: record())
    TestEnv.put_env_on_exit(:goodbase, :workload_selector, "media_fixture:audio")
    Process.put(:workload, @key)
    inventory(dynamic: [{Sweep, [scope: :installation]}])

    catalog = Plugins.candidate()
    assert catalog.selected_workloads == MapSet.new([@key])
    assert [%{workload: @key, module: Sweep}] = catalog.pgflow_groups
    assert_received :workloads
    refute_received :workloads
    assert_received :definitions
    refute_received :definitions
  end

  test "freezes exact keys once per candidate and retains selector semantics" do
    first = candidate()
    Process.put(:keys, [:media_fixture, @key])
    assert Catalog.list(first) == [@core, @key]
    assert Catalog.list(first) == [@core, @key]
    assert_received :workloads
    refute_received :workloads
    assert_received :definitions
    refute_received :definitions
    assert Workloads.select!(Catalog.list(first), "media_fixture") == MapSet.new([@key])
    assert Workloads.select!(Catalog.list(first), "none") == MapSet.new()

    assert_raise ArgumentError, fn ->
      Workloads.select!(Catalog.list(first), "media_fixture:video")
    end

    second = candidate()
    assert :media_fixture in Catalog.list(second)
    assert first.by_id[@id].contract_id == second.by_id[@id].contract_id
    assert first.by_id[@id].public == second.by_id[@id].public
  end

  test "rejects foreign, duplicate, invalid and undeclared keys" do
    for keys <- [[@core], [@key, @key], [{:media_fixture, nil}], [{:media_fixture, :"bad name"}]] do
      Process.put(:keys, keys)
      assert_raise ArgumentError, fn -> candidate(@core) end
    end

    Process.delete(:keys)

    for key <- [:media_fixture, :foreign, {:media_fixture, :video}] do
      assert_raise ArgumentError, fn -> candidate(key) end
    end
  end

  defp inventory(opts) do
    Process.put(:definitions, Map.merge(%{jobs: [], flows: [], dynamic: []}, Map.new(opts)))
  end

  test "a selected timer has no executor and runtimes cannot borrow another key" do
    source = %{plugin_id: @id, kind: :workload_source, options: %{module: __MODULE__}}
    runtime = %{plugin_id: @id, kind: :runtime, options: %{workload: @key}}
    plugin = %{app: :media_fixture, registrations: [source, runtime]}
    base = %Plugins.Catalog{order: [@id], by_id: %{@id => plugin}}

    Plugins.with_candidate(Catalog.resolve!(base), fn ->
      assert Workloads.enabled?(:media_fixture, :audio)
      assert Executor.children() == []
    end)

    for key <- [:media_fixture, @core, {:media_fixture, :missing}] do
      other = put_in(runtime.options.workload, key)

      assert_raise ArgumentError, fn ->
        Catalog.resolve!(put_in(base.by_id[@id].registrations, [source, other]))
      end
    end
  end

  test "requires exact options and package-owned checked handlers for every step" do
    for opts <- [
          [],
          [scope: :other],
          [scope: :account],
          [scope: :installation, scope: :installation],
          [scope: :installation, max_concurrency: 0],
          [scope: :installation, max_concurrency: nil],
          [scope: :installation, extra: true]
        ] do
      inventory(jobs: [{Sweep, opts}])
      assert_raise ArgumentError, fn -> candidate() end
    end

    for {kind, module} <- [
          jobs: Unchecked,
          flows: Inline,
          jobs: String,
          flows: Sweep,
          jobs: Transcode
        ] do
      inventory([{kind, [{module, [scope: :installation]}]}])
      assert_raise ArgumentError, fn -> candidate() end
    end

    inventory(dynamic: [{Sweep, [scope: :installation]}], jobs: [{Sweep, [scope: :installation]}])
    assert_raise ArgumentError, fn -> candidate() end
    inventory(extra: [])
    assert_raise ArgumentError, fn -> candidate() end
    inventory(jobs: [{Sweep, [scope: :installation]}])
    Application.put_env(:goodbase, :extra_pgflow_jobs, undeclared: Unchecked)
    assert_raise ArgumentError, ~r/undeclared/, fn -> candidate() end
    Application.put_env(:goodbase, :extra_pgflow_jobs, duplicate: Sweep)
    assert_raise ArgumentError, ~r/duplicate pgflow_queue/, fn -> candidate() end
  end

  test "producer sees the complete inventory, selected executor keeps per-worker limits" do
    inventory(
      jobs: [{Sweep, [scope: :installation, max_concurrency: 3]}],
      flows: [{Transcode, [scope: :account, max_concurrency: 2]}]
    )

    Plugins.with_candidate(candidate(), fn ->
      assert [{PgFlow, opts}] = Executor.children()
      assert opts[:jobs] == [Sweep]
      assert opts[:flows] == [Transcode]

      assert PgFlow.Config.validate!(opts)[:worker_options] == %{
               Sweep => [max_concurrency: 3],
               Transcode => [max_concurrency: 2]
             }

      assert :disabled = Executor.start_worker(Sweep, workload: @key)
      Workloads.commit!(MapSet.new())
      assert [] == Executor.children()
      assert Executor.runtime_opts()[:jobs] == [Sweep]
      assert Executor.runtime_opts()[:flows] == [Transcode]
    end)
  end

  test "Agent and WebRTC groups share the single Core executor without declaring Core" do
    load(:agent_fixture, [AgentGroup, Sweep])
    load(:recording_fixture, [RecordingGroup, Transcode])

    plugins =
      for {id, app, group} <- [
            {"agent", :agent_fixture, AgentGroup},
            {"webrtc", :recording_fixture, RecordingGroup}
          ],
          into: %{} do
        row = %{
          kind: :pgflow_group,
          key: "main",
          plugin_id: id,
          options: %{module: group, workload: @core}
        }

        {id, %{app: app, registrations: [row], activation: :installation, contract_id: "v1"}}
      end

    catalog = Catalog.resolve!(%Plugins.Catalog{order: Map.keys(plugins), by_id: plugins})
    assert [@core] == Catalog.list(catalog)
    Workloads.commit!(MapSet.new([@core]))

    Plugins.with_candidate(catalog, fn ->
      assert [{PgFlow, opts}] = Executor.children()
      assert opts[:jobs] == [Sweep]
      assert opts[:flows] == [Transcode]
    end)
  end

  defp start_executor(opts) do
    for key <- [{PgFlow, :repo}, {PgFlow, :config}] do
      previous = :persistent_term.get(key, :absent)

      on_exit(fn -> restore(key, previous) end)
    end

    on_exit(fn -> PgFlow.FlowRegistry.unregister(Sweep) end)
    start_supervised!({PgFlow, opts})
  end

  defp restore(key, :absent), do: :persistent_term.erase(key)
  defp restore(key, value), do: :persistent_term.put(key, value)

  defp install do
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
  end

  test "dynamic-only selection starts an empty executor and allows only frozen starts under current authority" do
    inventory(dynamic: [{Sweep, [scope: :installation, max_concurrency: 3]}])

    Plugins.with_candidate(candidate(), fn ->
      inventory(dynamic: [])
      assert [{PgFlow, opts}] = Executor.children()
      assert opts[:jobs] == []
      assert Executor.runtime_opts()[:jobs] == [Sweep]
      assert :disabled = Executor.start_plugin_worker(@id, "media", Sweep)
      install()
      assert :disabled = Executor.start_worker(Sweep, workload: @key)
      assert :disabled = Executor.start_worker(Unchecked, workload: @key)
      assert :disabled = Executor.start_plugin_worker("other", "media", Sweep)
      assert :disabled = Executor.start_plugin_worker(@id, "other", Sweep)
      assert :disabled = Executor.start_plugin_worker(@id, "media", Unchecked)
      start_executor(opts)
      assert {:ok, pid} = Executor.start_plugin_worker(@id, "media", Sweep)
      assert {:ok, ^pid} = Executor.start_plugin_worker(@id, "media", Sweep)
      assert %{pid: ^pid, configured_max_concurrency: 3} = PgFlow.check_worker(Sweep)
      assert %{} == Sweep.execute_authorized(%{}, nil)
      Workloads.commit!(MapSet.new())
      assert :disabled = Executor.start_plugin_worker(@id, "media", Sweep)
      assert_raise RuntimeError, fn -> Sweep.execute_authorized(%{}, nil) end
      Workloads.commit!(MapSet.new([@key]))
      fixture = from i in Installation, where: i.plugin_id == ^@id
      {1, _} = Repo.update_all(fixture, set: [enabled: false, status: :disabled])
      assert :disabled = Executor.start_plugin_worker(@id, "media", Sweep)
      assert_raise RuntimeError, fn -> Sweep.execute_authorized(%{}, nil) end
      {1, _} = Repo.update_all(fixture, set: [enabled: true, status: :active, contract_id: "v2"])
      assert :disabled = Executor.start_plugin_worker(@id, "media", Sweep)
      assert_raise RuntimeError, fn -> Sweep.execute_authorized(%{}, nil) end
    end)
  end

  defp bind(installation, input, role) do
    # Drain binding notifications while the sandbox owner still holds its connection.
    on_exit(:drain_bindings, fn -> Plugins.Reconciler.repair() end)

    account = account_fixture()
    user = user_fixture()
    account_user_fixture(user, account, role)
    {:ok, scope} = GoodBase.Authorization.load_scope(user_scope_fixture(user), account)

    binding = Store.get(account.id, @id)
    assert binding.source_generation == installation.generation
    assert binding.enabled

    Process.put({:authority, input}, {scope, "roles:manage", binding.generation})
    binding
  end

  test "a queued job checks current permissions again after a role is revoked" do
    inventory(jobs: [{AccountJob, [scope: :account]}])

    Plugins.with_candidate(candidate(), fn ->
      bind(install(), "record", :admin)
      {scope, _, _} = Process.get({:authority, "record"})
      deliver = AccountJob.__pgflow_handler__(:deliver)
      assert "record" == deliver.("record", nil)

      Repo.delete_all(
        from role in AccountUserRole, where: role.account_user_id == ^scope.account_user.id
      )

      assert_raise RuntimeError, ~r/authority unavailable/, fn -> deliver.("record", nil) end
    end)
  end

  test "each step checks permission and the queued generation independently on retry" do
    inventory(flows: [{Transcode, [scope: :account]}])

    Plugins.with_candidate(candidate(), fn ->
      installation = install()
      first = bind(installation, "a", :owner)
      bind(installation, "b", :owner)
      bind(installation, "c", nil)
      read = Transcode.__pgflow_handler__(:read)
      write = Transcode.__pgflow_handler__(:write)
      assert {:read, "a"} = read.("a", nil)
      Repo.update!(change(first, generation: Ecto.UUID.generate()))
      assert_raise RuntimeError, fn -> read.("a", nil) end
      assert_raise RuntimeError, fn -> write.("a", nil) end
      assert_raise RuntimeError, fn -> read.("c", nil) end
      assert_raise RuntimeError, fn -> read.(nil, nil) end
      assert {:write, "b"} = write.("b", nil)
    end)
  end

  test "with_commit_check commits while current and rejects stale installation or account authority" do
    inventory(
      jobs: [
        {Sweep, [scope: :installation]},
        {AccountJob, [scope: :account]}
      ]
    )

    Plugins.with_candidate(candidate(), fn ->
      installation = install()
      binding = bind(installation, "acct", :admin)

      assert PluginGroup.current_authority() == nil
      assert {:error, :stale_authority} = PluginGroup.with_commit_check(fn -> {:ok, :nope} end)

      # Installation scope: succeeds while generation matches, fails once rotated
      assert {:ok, rotated} =
               PluginGroup.run!(Sweep, :job, %{}, nil, fn ->
                 token = PluginGroup.current_authority()
                 assert token.scope == :installation
                 assert token.installation_generation == installation.generation

                 assert {:ok, :written} = PluginGroup.with_commit_check(fn -> {:ok, :written} end)

                 rotated = Repo.update!(change(installation, generation: Ecto.UUID.generate()))

                 assert {:error, :stale_authority} =
                          PluginGroup.with_commit_check(fn -> {:ok, :should_not_commit} end)

                 {:ok, rotated}
               end)

      assert PluginGroup.current_authority() == nil

      # Restore installation and verify account-scoped commit check rejects binding rotation
      Repo.update!(change(rotated, generation: installation.generation))

      assert :checked =
               PluginGroup.run!(AccountJob, :job, "acct", nil, fn ->
                 assert {:ok, :ok_before} =
                          PluginGroup.with_commit_check(fn -> {:ok, :ok_before} end)

                 Repo.update!(change(binding, generation: Ecto.UUID.generate()))

                 assert {:error, :stale_authority} =
                          PluginGroup.with_commit_check(fn -> {:ok, :stale} end)

                 :checked
               end)

      assert PluginGroup.current_authority() == nil
    end)
  end
end

defmodule GoodBase.PgFlow.PluginGroupTransactionBoundaryTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Hooks, Plugins, Repo, TestEnv}
  alias GoodBase.PgFlow, as: Executor
  alias GoodBase.PgFlow.PluginGroup
  alias GoodBase.Plugins.{Installation, Installed}
  alias GoodBase.Workloads.Catalog

  @id "media.tx_boundary"
  @key {:media_tx_fixture, :audio}

  defmodule TxProbeJob do
    use PgFlow.Job
    use PluginGroup
    @job queue: :media_tx_probe

    perform do
      &__MODULE__.execute_authorized/2
    end

    defp execute(:job, _input, _ctx) do
      in_tx_body = Repo.in_transaction?()

      {:ok, in_tx_commit} =
        PluginGroup.with_commit_check(fn -> {:ok, Repo.in_transaction?()} end)

      {in_tx_body, in_tx_commit}
    end
  end

  def workloads, do: [@key]
  def definitions, do: %{jobs: [{TxProbeJob, [scope: :installation]}], flows: [], dynamic: []}

  def manifest do
    %{
      "id" => @id,
      "version" => "1.0.0",
      "format" => 1,
      "host_api" => "~> 1.0",
      "requires" => [],
      "services" => [],
      "schema" => nil,
      "handlers" => []
    }
  end

  def handle(_, _, _, _), do: :ok

  def registrations do
    [
      %{key: "source", kind: :workload_source, capability: nil, options: %{module: __MODULE__}},
      %{
        kind: :pgflow_group,
        key: "media_tx",
        capability: nil,
        options: %{module: __MODULE__, workload: @key}
      }
    ]
  end

  test "execute body runs outside any Repo transaction while commit check runs inside one" do
    :ok =
      :application.load(
        {:application, :media_tx_fixture, [vsn: ~c"1.0.0", modules: [__MODULE__, TxProbeJob]]}
      )

    on_exit(fn -> Application.unload(:media_tx_fixture) end)

    TestEnv.put_env_on_exit(:pgflow, :repo, Repo)
    TestEnv.put_env_on_exit(:goodbase, :extra_workloads, goodbase: Executor)
    TestEnv.put_env_on_exit(:goodbase, :extra_pgflow_jobs, [])
    TestEnv.put_env_on_exit(:goodbase, :extra_pgflow_flows, [])
    TestEnv.put_env_on_exit(:goodbase, :extra_pgflow_consumers, [])
    # A product's own jobs and flows, from config/user_app.exs.
    TestEnv.put_env_on_exit(:goodbase, Executor, [])
    TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: Repo)
    TestEnv.put_env_on_exit(:goodbase, :selected_workloads, MapSet.new([@key]))

    :ok = Sandbox.checkout(Repo, sandbox: false)
    import Ecto.Query
    Repo.delete_all(from i in Installation, where: i.plugin_id == ^@id)

    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)
      Repo.delete_all(from i in Installation, where: i.plugin_id == ^@id)
    end)

    record = %{
      id: @id,
      app: :media_tx_fixture,
      entry: __MODULE__,
      activation: :installation,
      grants: [],
      allowed_kinds: [:workload_source, :pgflow_group]
    }

    catalog = Plugins.Catalog.build!([record], %Hooks.Catalog{})
    candidate = Catalog.resolve!(%{catalog | activation: Installed.build!(catalog)})

    Plugins.with_candidate(candidate, fn ->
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

      refute Repo.in_transaction?()
      assert {false, true} == TxProbeJob.execute_authorized(%{}, nil)
      refute Repo.in_transaction?()
    end)
  end
end
