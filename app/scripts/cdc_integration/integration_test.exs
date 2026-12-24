unless Mix.env() == :test and
         Regex.match?(
           ~r/^goodbase(_[a-zA-Z0-9_]+)?_test_cdc_integration_[0-9]+$/,
           GoodBase.Repo.config()[:database]
         ) do
  raise "use MIX_ENV=test and a new MIX_TEST_PARTITION=_cdc_integration_<digits>"
end

unless Code.ensure_loaded?(GoodBase.CDC) and Code.ensure_loaded?(GoodBase.Routines.Summaries) do
  raise "scripts/cdc_integration/integration_test.exs requires the opt-in goodbase_cdc app and the goodbase-plugin-routines plugin"
end

Code.require_file("provider.exs", __DIR__)
ExUnit.start(autorun: false)

defmodule GoodBase.CdcIntegrationTest do
  use ExUnit.Case, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.CDC
  import Phoenix.ChannelTest
  import Phoenix.ConnTest
  import Plug.Conn
  alias GoodBase.{CDC, Realtime, Repo, ServiceAccounts, Spending, TestEnv, CdcIntegrationProvider}
  alias GoodBase.CDC.{Dispatcher, Manifest, Reader, Triggers}
  alias GoodBase.CDC.Triggers.{Access, ActionJob, Dispatch, Rules, Service}
  alias GoodBase.Routines.Summaries
  alias GoodBase.Spending.Gate
  alias GoodBaseWeb.{ApiSocket, AppChannel, OauthFlow}
  @endpoint GoodBaseWeb.Endpoint

  defmodule Index do
    use PgFlow.Job
    @job queue: :integration_index, max_attempts: 3, base_delay: 30, timeout: 60
    perform do
      fn _, ctx -> Dispatch.step(__MODULE__, ctx) end
    end

    def cdc_schema, do: %{"id" => :integer}
    def cdc_authorized?(_, %{"id" => id}), do: id > 0

    def cdc_perform(_, scope, _, _) do
      principal = GoodBase.Accounts.Scope.principal(scope)

      Repo.after_commit(fn ->
        send(Process.whereis(:cdc_integration_test), {:indexed, principal})
      end)

      :ok
    end
  end

  defmodule LocalAction do
    use Jido.Action, name: "integration_local", schema: [id: [type: :integer, required: true]]

    def run(%{id: id}, ctx) do
      send(ctx.recorder, {:attempt, self(), Repo.in_transaction?()})

      case id do
        0 -> {:error, :temporary}
        1 -> {:error, :stale}
        _ -> {:ok, %{id: id}}
      end
    end
  end

  test "Jido executes inline once and preserves product error reasons" do
    pid = self()

    Repo.transaction(fn ->
      for {id, reason} <- [{0, :temporary}, {1, :stale}, {2, :ok}] do
        result =
          Jido.Exec.run(LocalAction, %{id: id}, %{recorder: pid},
            max_retries: 0,
            timeout: 0,
            telemetry: :silent
          )

        assert_received {:attempt, ^pid, true}
        refute_received {:attempt, _, _}

        if reason == :ok do
          assert {:ok, %{id: ^id}} = result
        else
          assert {:error, %Jido.Action.Error.ExecutionFailureError{details: %{reason: ^reason}}} =
                   result
        end
      end
    end)
  end

  defmodule Adapter do
    def validate(Index, _, []), do: :ok
    def request(Index, _, %{max_retries: 0}), do: {:ok, 10}
    def run(_, _, _), do: raise("unfunded action")
  end

  defmodule Server do
    use GoodBase.MCP.Server,
      name: "integration",
      version: "1.0.0",
      instructions: "Read summaries",
      components: [GoodBase.Routines.MCP.SummaryTools]
  end

  test "one WAL commit fans out to OAuth and independent service and delegated runs" do
    Process.register(self(), :cdc_integration_test)
    name = "integration_items"
    table = "public." <> name
    opts = configure(name, table)
    query("CREATE TABLE #{table}(account_id uuid NOT NULL,id int PRIMARY KEY)")

    query(
      "CREATE PUBLICATION #{name} FOR TABLE #{table},cdc_trigger_markers WITH (publish='insert')"
    )

    query("SELECT pg_create_logical_replication_slot($1,'pgoutput')", [name])

    on_exit(fn ->
      query("SELECT pg_drop_replication_slot($1)", [name])
      query("DROP PUBLICATION #{name}")
      query("DROP TABLE #{table}")
    end)

    {:ok, _} = PgFlow.Worker.Bootstrap.prepare(Repo, Index.__pgflow_definition__())
    {:ok, _} = PgFlow.Worker.Bootstrap.prepare(Repo, ActionJob.__pgflow_definition__())
    Manifest.register!(opts)
    %{user: user, account: account} = member_with_template_role("owner")
    scope = account_scope_fixture(user, account)
    {:ok, bot} = ServiceAccounts.create(scope, %{name: "Indexer", purpose: "Integration"})

    {:ok, bot} =
      ServiceAccounts.replace_permissions(scope, bot.id, ["files:view"],
        lock_version: bot.lock_version,
        reason: "index"
      )

    {:ok, _} = Triggers.grant(scope, "human_index", {:membership, scope.account_user.id})
    {:ok, _} = Triggers.grant(scope, "bot_index", {:service_account, bot.id, bot.generation})
    {:ok, _} = Triggers.grant(scope, "paid_index", {:service_account, bot.id, bot.generation})
    call = lose_claiming_node(scope, bot)
    socket = join_oauth(user, account)

    insert = fn id ->
      query("INSERT INTO #{table} VALUES ($1::text::uuid,$2)", [account.id, id])
    end

    {:error, :abort} =
      Repo.transaction(fn ->
        insert.(1)
        Repo.rollback(:abort)
      end)

    insert.(2)
    {:ok, reader} = Reader.connect!(opts)
    Process.unlink(reader)

    try do
      eventually(fn -> query("SELECT count(*) FROM cdc_trigger_intents").rows == [[3]] end)
    after
      Supervisor.stop(reader)
    end

    assert [[%{}]] = query("SELECT fields FROM cdc_work WHERE stream=$1", [name]).rows
    assert :complete = Dispatcher.once(opts)
    assert_push("invalidate", frame, 2000)
    assert frame == %{v: 1}
    assert [{:ok, _}] = Dispatch.once()
    assert [{:ok, _}] = Dispatch.once()
    assert [{:ok, _}] = Dispatch.once()
    verify_reconciliation_lock(account.id)
    assert {:ok, [%{execution_id: id, rule: "human_index"} = summary]} = Summaries.list(scope)
    GoodBase.MCPEnv.put_mcp_server(Server)
    mcp = %{account: account, token: OauthFlow.access_token(user, account)}

    assert GoodBaseWeb.MCPCase.call_tool(mcp, "list_run_summaries") == %{
             "summaries" => [%{"execution_id" => id, "rule" => "human_index"}]
           }

    assert map_size(summary) == 2
    assert {:ok, ^summary} = Summaries.fetch(scope, id)
    %{user: other, account: foreign} = member_with_template_role("owner")
    assert {:error, :not_found} = Summaries.fetch(account_scope_fixture(other, foreign), id)

    query("UPDATE account_users SET locked_at=now() WHERE id=$1::text::uuid", [
      scope.account_user.id
    ])

    assert {:error, :not_found} = Summaries.fetch(scope, id)
    :ok = Realtime.invalidate(account.id, "items")
    assert_push("access_revoked", %{v: 1}, 2000)
    refute_push("invalidate", _, 200)
    eventually(fn -> not Process.alive?(socket.channel_pid) end)

    {:ok, workers} =
      PgFlow.start_link(
        repo: Repo,
        cron_backend: :disabled,
        jobs: [Index, ActionJob],
        signal_strategy: :polling
      )

    try do
      principal = {:service_account, bot.id, bot.generation}
      assert_receive {:indexed, ^principal}, 10000

      eventually(fn ->
        query(
          "SELECT count(*) FROM pgflow.runs p JOIN cdc_trigger_executions e USING(run_id) WHERE p.status='completed'"
        ).rows == [[3]]
      end)

      Dispatch.reconcile()
      Dispatch.reconcile()

      assert [["complete"], ["denied"]] =
               query(
                 "SELECT state FROM cdc_trigger_intents WHERE rule IN ('bot_index','human_index') ORDER BY rule"
               ).rows

      refute_received {:indexed, _}

      assert [["budget_exhausted"]] =
               query("SELECT state FROM cdc_trigger_intents WHERE rule='paid_index'").rows

      assert [[^call, "sending"]] = query("SELECT id::text,state FROM spending_calls").rows
      query("UPDATE spending_calls SET due_at=now()")
      assert {:ok, 1} = Spending.sweep()
      assert [[^call, "uncertain"]] = query("SELECT id::text,state FROM spending_calls").rows
      query("UPDATE spending_calls SET due_at=now()")
      assert {:ok, :settled} = Spending.reconcile()
      assert {:ok, :idle} = Spending.reconcile()
      assert [[^call, "confirmed"]] = query("SELECT id::text,state FROM spending_calls").rows
    after
      Supervisor.stop(workers)
    end
  end

  defp verify_reconciliation_lock(account) do
    {:ok, waiter} =
      Repo.transaction(fn ->
        [[id]] =
          query("SELECT id::text FROM cdc_trigger_intents WHERE rule='paid_index' FOR UPDATE").rows

        parent = self()

        waiter =
          Task.async(fn ->
            Repo.transaction(fn ->
              [[pid]] = query("SELECT pg_backend_pid()").rows
              send(parent, {:backend, pid})
              Dispatch.locked(id, account, "running")
            end)
          end)

        assert_receive {:backend, pid}, 2000

        eventually(fn ->
          query("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid]).rows == [[true]]
        end)

        waiter
      end)

    assert {:ok, %{"rule" => "paid_index"}} = Task.await(waiter)
  end

  defp lose_claiming_node(scope, bot) do
    op = %{
      adapter: CdcIntegrationProvider,
      permission: "files:view",
      provider: "fake",
      project: "integration",
      sku: "tiny",
      rule: nil,
      version: "v1",
      policy: %{classification: "public", redaction: "strict", tools: []},
      timeout: 10,
      maximum: %{"tokens" => 10},
      price_ceiling: 10,
      lifetime: %{"money" => 10, "calls" => 1},
      lines: %{"tokens" => %{"rate" => 1, "increment" => 1, "minimum" => 0, "block" => 1}},
      starts: 0,
      ends: 4_000_000_000,
      secret: :crypto.strong_rand_bytes(32)
    }

    paid = Map.merge(op, %{rule: "paid_index", authority: ActionJob})

    TestEnv.put_env_on_exit(:goodbase, Spending,
      enabled: true,
      operations: %{"external" => op, "paid" => paid}
    )

    admin = user_scope_fixture(superadmin_fixture())
    account = scope.account.id

    for key <- [
          "installation",
          "account/" <> account,
          "principal/" <> scope.user.id,
          "principal/" <> bot.id,
          "operation/" <> account <> "/external",
          "operation/" <> account <> "/paid",
          "rule/" <> account <> "/paid_index",
          "provider/fake",
          "sku/tiny"
        ] do
      money = if key == "account/" <> account, do: 10, else: 100

      {:ok, 1} =
        Spending.set_policy(admin, key, 0, %{"money" => money, "calls" => 10}, "integration")
    end

    {:ok, root} = Spending.open(scope, "external", Ecto.UUID.generate())

    {:ok, peer, _} =
      :peer.start_link(%{
        connection: :standard_io,
        args: [~c"+S", ~c"2:2", ~c"-pa" | :code.get_path()]
      })

    try do
      :peer.call(peer, Application, :ensure_all_started, [:elixir])
      :peer.call(peer, Code, :require_file, [Path.join(__DIR__, "provider.exs")])

      :ok =
        :peer.call(
          peer,
          CdcIntegrationProvider,
          :start,
          [Application.get_all_env(:goodbase)],
          15000
        )

      {:ok, competing} = Spending.open(scope, "external", Ecto.UUID.generate())
      remote = Task.async(fn -> :peer.call(peer, Gate, :reserve, [scope, root, "remote", 10]) end)
      local = Gate.reserve(scope, competing, "local", 10)
      results = [local, Task.await(remote)]

      assert [{:error, {:period_limit, _, _, "daily"}}, {:ok, {:reserved, call}}] =
               Enum.sort(results)

      {:ok, {sending, _}} = :peer.call(peer, Gate, :claim, [scope, call, 10])
      sending.id
    after
      :peer.stop(peer)
    end
  end

  defp join_oauth(user, account) do
    :ok = GoodBase.Oauth.Provisioning.provision()
    bearer = OauthFlow.api_access_token(user, scope: "api:read")

    %{"data" => %{"token" => token}} =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> bearer)
      |> post("/api/v1/socket_token")
      |> json_response(200)

    {:ok, socket} = Phoenix.ChannelTest.connect(ApiSocket, %{"token" => token})

    {:ok, %{v: 1}, joined} =
      subscribe_and_join(socket, AppChannel, "app:changes:#{account.slug}:items", %{
        "v" => 1,
        "account_id" => account.id
      })

    joined
  end

  defp configure(name, table) do
    features = Application.get_env(:goodbase, :extra_permission_features, [])

    TestEnv.put_env_on_exit(
      :goodbase,
      :extra_permission_features,
      Keyword.merge(features, cdc: CDC.Permissions, routines: GoodBase.Routines.Permissions)
    )

    TestEnv.put_env_on_exit(:goodbase, ServiceAccounts,
      safe_permissions: ["files:view"],
      resolvers: [cdc: Service]
    )

    TestEnv.put_env_on_exit(:goodbase_cdc, Service, [Index])
    TestEnv.put_env_on_exit(:goodbase_routines, :summary_provider, Access)
    TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: Repo, jobs: [Index, ActionJob], flows: [])
    TestEnv.put_env_on_exit(:goodbase_web, :api_channels, %{"changes" => Realtime.ChangesChannel})

    TestEnv.put_env_on_exit(:goodbase_realtime, :resources,
      items: [
        permission: "files:view",
        audience: :account,
        sources: [[stream: name, table: table, operations: [:insert]]]
      ]
    )

    rule = [
      version: 1,
      table: table,
      operations: [:insert],
      target: {:job, Index},
      permission: "files:view",
      input: %{"id" => {:after, "id"}},
      writes: []
    ]

    TestEnv.put_env_on_exit(:goodbase_cdc, Triggers,
      enabled: true,
      mode: :live,
      action_adapter: Adapter,
      rules: [
        human_index: rule ++ [visibility: :owner, expose: [:rule]],
        bot_index: rule,
        paid_index: Keyword.merge(rule, target: {:action, Index}, spending: "paid")
      ]
    )

    marker = [
      account_column: "account_id",
      key: ["id"],
      operations: [insert: [fields: ["id"], routes: [triggers: [fields: ["id"]]]]]
    ]

    product =
      put_in(marker, [:operations, :insert, :routes, :items_live], resource: :items, fields: [])

    conn = [
      hostname: "localhost",
      port: Repo.config()[:port] || 5432,
      username: "cdc_reader",
      password: "unused",
      database: Repo.config()[:database],
      ssl: [verify: :verify_peer, cacertfile: System.fetch_env!("CDC_TEST_CA")]
    ]

    opts = [
      enabled: true,
      connection: conn,
      stream: name,
      publication: name,
      slot_name: name,
      destinations: [triggers: Triggers, items_live: Realtime.CDCDestination],
      tables: %{table => product, Rules.marker() => marker}
    ]

    TestEnv.put_env_on_exit(:goodbase_cdc, CDC, opts)
    opts
  end

  defp eventually(fun, attempts \\ 100)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, n) do
    unless fun.() do
      Process.sleep(100)
      eventually(fun, n - 1)
    end
  end
end

if ExUnit.run().failures > 0, do: System.halt(1)
