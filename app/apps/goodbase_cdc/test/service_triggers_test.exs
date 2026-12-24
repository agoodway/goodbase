defmodule GoodBase.CDC.ServiceTriggersTest do
  use ExUnit.Case, async: false
  import GoodBase.CDC
  import GoodBase.AuthorizationFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.Scope
  alias GoodBase.CDC.{Manifest, Reader, Triggers}
  alias GoodBase.CDC.Triggers.{Access, Backfill, Dispatch, Rules, Service}
  alias GoodBase.Repo
  alias GoodBase.ServiceAccounts
  alias PgFlow.Worker.Bootstrap

  defmodule Flow do
    use PgFlow.Flow
    @flow queue: :cdc_service_flow, max_attempts: 3, base_delay: 1, timeout: 60
    step :first do
      fn _, ctx -> Dispatch.step(__MODULE__, ctx) end
    end

    step :second, depends_on: [:first] do
      fn _, ctx -> Dispatch.step(__MODULE__, ctx) end
    end

    def cdc_schema, do: %{"id" => :integer, "revision" => :integer}
    def cdc_batch(_, nil, _), do: {[%{"id" => 3, "revision" => 1}], nil}
    def cdc_authorized?(_, input), do: input["id"] > 0

    def cdc_perform(step, scope, input, key) do
      if step == :first do
        if :ets.insert_new(:service_trigger_test, {:first, key}) do
          send(Process.whereis(:service_trigger_test), {:retry, scope.execution.ref, key})
          raise "transient test failure"
        end

        Repo.after_commit(fn ->
          send(Process.whereis(:service_trigger_test), {:committed, self()})

          receive do
            :resume -> :ok
          after
            5000 -> raise "timeout"
          end
        end)
      end

      send(Process.whereis(:service_trigger_test), {:effect, scope, step, input, key})
      :ok
    end
  end

  defp env(app, key, value) do
    prev = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case prev do
        {:ok, val} -> Application.put_env(app, key, val)
        _ -> Application.delete_env(app, key)
      end
    end)
  end

  setup do
    env(
      :goodbase,
      :extra_permission_features,
      Keyword.put(
        Application.get_env(:goodbase, :extra_permission_features, []),
        :cdc,
        GoodBase.CDC.Permissions
      )
    )

    env(:goodbase, ServiceAccounts, safe_permissions: ["files:view"], resolvers: [cdc: Service])
    env(:goodbase, PgFlow, repo: Repo, jobs: [], flows: [Flow])
    name = "tickets_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    table = "public." <> name

    rule = [
      version: :rand.uniform(2_000_000_000),
      table: table,
      operations: [:insert],
      target: {:flow, Flow},
      permission: "files:view",
      input: %{"id" => {:after, "id"}, "revision" => {:after, "revision"}},
      revision_key: ["id", "revision"],
      writes: ["public.search"],
      serialize_by: "id"
    ]

    env(:goodbase_cdc, Triggers, enabled: true, mode: :live, rules: [index: rule])

    spec = [
      account_column: "account_id",
      key: ["id"],
      operations: [insert: [fields: ["id"], routes: [triggers: [fields: ["id"]]]]]
    ]

    product =
      put_in(spec, [:operations, :insert],
        fields: ["id", "revision"],
        routes: [triggers: [fields: ["id", "revision"]]]
      )

    opts = [
      enabled: true,
      stream: name,
      publication: name,
      slot_name: name,
      destinations: [triggers: Triggers],
      tables: %{table => product, Rules.marker() => spec}
    ]

    env(:goodbase_cdc, GoodBase.CDC, opts)
    %{name: name, table: table, opts: opts, rule: rule}
  end

  defp eventually(fun, n \\ 100)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, n) do
    unless fun.() do
      Process.sleep(100)
      eventually(fun, n - 1)
    end
  end

  @tag :logical
  test "service grants survive grantor removal and stop across suspension and resume", %{
    name: name,
    table: table,
    opts: opts
  } do
    Process.register(self(), :service_trigger_test)
    :ets.new(:service_trigger_test, [:named_table, :public])
    Sandbox.mode(Repo, :auto)

    on_exit(fn ->
      query(
        "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name=$1 AND NOT active",
        [name]
      )

      query("DROP PUBLICATION IF EXISTS #{name}")
      query("DROP TABLE IF EXISTS #{table}")
      Sandbox.mode(Repo, :manual)
    end)

    conn = [
      hostname: "localhost",
      port: Repo.config()[:port] || 5432,
      username: "cdc_reader",
      password: "unused",
      database: Repo.config()[:database],
      ssl: [verify: :verify_peer, cacertfile: System.fetch_env!("CDC_TEST_CA")]
    ]

    opts = Keyword.put(opts, :connection, conn)

    query(
      "CREATE TABLE #{table}(account_id uuid NOT NULL,id int NOT NULL,revision int NOT NULL DEFAULT 1,PRIMARY KEY(account_id,id))"
    )

    query(
      "CREATE PUBLICATION #{name} FOR TABLE #{table},cdc_trigger_markers WITH (publish='insert')"
    )

    query("SELECT pg_create_logical_replication_slot($1,'pgoutput')", [name])

    {:ok, _} = Bootstrap.prepare(Repo, Flow.__pgflow_definition__())

    Manifest.register!(opts)

    %{account: a, user: u} =
      member_with_custom_role(
        permissions:
          ~w(cdc:manage cdc:replay files:view service_accounts:manage service_accounts:delegate service_accounts:view)
      )

    scope = account_scope_fixture(u, a)
    owner = GoodBase.AccountsFixtures.user_fixture()
    GoodBase.AccountsFixtures.account_user_fixture(owner, a, :owner)
    manager = account_scope_fixture(owner, a)
    {:ok, bot} = ServiceAccounts.create(scope, %{name: "Index", purpose: "Index records"})
    principal = fn bot -> {:service_account, bot.id, bot.generation} end
    assert {:error, :not_allowed} = Triggers.grant(scope, "index", principal.(bot))
    env(:goodbase_cdc, Service, [Flow])
    assert {:error, :not_allowed} = Triggers.grant(scope, "index", principal.(bot))

    {:ok, service} =
      ServiceAccounts.replace_permissions(scope, bot.id, ["files:view"], options(bot))

    assert {:error, :not_allowed} = Triggers.grant(scope, "index", principal.(bot))
    {:ok, grant} = Triggers.grant(scope, "index", principal.(service))

    assert_raise Postgrex.Error, ~r/immutable CDC binding/, fn ->
      query(
        "UPDATE cdc_trigger_grants SET service_generation=service_generation+1 WHERE id=$1::text::uuid",
        [grant]
      )
    end

    query("DELETE FROM account_users WHERE id=$1::text::uuid", [scope.account_user.id])
    query("INSERT INTO #{table}(account_id,id) VALUES ($1::text::uuid,1)", [a.id])
    {:ok, pid} = Reader.connect!(opts)
    Process.unlink(pid)

    try do
      eventually(fn ->
        query("SELECT id FROM cdc_trigger_intents WHERE grant_id=$1::text::uuid", [grant]).num_rows ==
          1
      end)

      [[intent]] =
        query(
          "UPDATE cdc_trigger_intents SET state='dead' WHERE grant_id=$1::text::uuid RETURNING id::text",
          [grant]
        ).rows

      assert {:ok, {:error, :unauthorized}} =
               Repo.transaction(fn ->
                 GoodBase.Authorization.load_execution_scope(
                   a.id,
                   principal.(service),
                   {:cdc, intent}
                 )
               end)

      settings = Application.fetch_env!(:goodbase, ServiceAccounts)

      Application.put_env(
        :goodbase,
        ServiceAccounts,
        Keyword.put(settings, :safe_permissions, [])
      )

      assert {:error, :not_found} = Access.replay(manager, intent)
      Application.put_env(:goodbase, ServiceAccounts, settings)
      assert {:ok, ^intent} = Access.replay(manager, intent)
      assert [{:ok, run}] = Dispatch.once()

      [[execution]] =
        query("SELECT id::text FROM cdc_trigger_executions WHERE run_id=$1::text::uuid", [run]).rows

      assert_raise Postgrex.Error, ~r/immutable CDC binding/, fn ->
        query(
          "UPDATE cdc_trigger_executions SET run_id=gen_random_uuid() WHERE id=$1::text::uuid",
          [execution]
        )
      end

      assert {:ok, scan} = Backfill.start(manager, "index")
      Backfill.poll()
      assert {:ok, %{state: "done", processed: 1}} = Backfill.progress(manager, scan)

      {:ok, workers} =
        PgFlow.start_link(
          repo: Repo,
          cron_backend: :disabled,
          jobs: [],
          flows: [Flow],
          signal_strategy: :polling
        )

      try do
        assert_receive {:retry, ^execution, key}, 8000
        assert_receive {:committed, worker}, 10_000
        assert_receive {:effect, bound, :first, %{"id" => 1}, ^key}
        assert is_nil(bound.user) and is_nil(bound.account_user)
        assert bound.execution.ref == execution
        assert bound.execution.grant.grant_id == grant
        assert Scope.principal(bound) == principal.(service)

        assert [[nil, nil]] =
                 query(
                   "SELECT user_id,membership_id FROM execution_events WHERE service_account_id=$1::text::uuid AND details->>'execution_id'=$2 AND details->>'grant_id'=$3",
                   [service.id, execution, grant]
                 ).rows

        assert {:error, :unauthorized} = GoodBase.Authorization.authorize(bound, "files:view")
        {:ok, stopped} = ServiceAccounts.suspend(manager, service.id, options(service))
        {:ok, resumed} = ServiceAccounts.resume(manager, service.id, options(stopped))
        send(worker, :resume)

        eventually(fn ->
          query("SELECT outcome FROM cdc_trigger_executions WHERE id=$1::text::uuid", [execution]).rows ==
            [["denied"]]
        end)

        eventually(fn ->
          Dispatch.reconcile()

          query("SELECT state FROM cdc_trigger_intents WHERE id=$1::text::uuid", [intent]).rows ==
            [["denied"]]
        end)

        assert [["system:cdc"]] =
                 query(
                   "SELECT actor FROM cdc_trigger_events WHERE grant_id=$1::text::uuid AND action='denied' AND details->>'execution_id'=$2",
                   [grant, execution]
                 ).rows

        assert [[actor]] =
                 query(
                   "SELECT actor FROM cdc_trigger_events WHERE grant_id=$1::text::uuid AND action='effect' AND details->>'execution_id'=$2",
                   [grant, execution]
                 ).rows

        assert actor == "service:" <> service.id
        Dispatch.once()

        assert [["cancelled"]] =
                 query("SELECT state FROM cdc_trigger_intents WHERE backfill=$1::text::uuid", [
                   scan
                 ]).rows

        assert {:error, :not_allowed} = Backfill.start(manager, "index")
        refute_received {:effect, _, :second, _, _}
        assert {:ok, ^grant} = Triggers.revoke(manager, grant)
        assert {:ok, new} = Triggers.grant(manager, "index", principal.(resumed))
        assert new != grant

        eventually(fn ->
          query("SELECT boundary IS NOT NULL FROM cdc_trigger_grants WHERE id=$1::text::uuid", [
            new
          ]).rows == [[true]]
        end)

        assert {:ok, pending} = Backfill.start(manager, "index")
        Backfill.poll()
        assert {:ok, _} = ServiceAccounts.revoke(manager, resumed.id, options(resumed))
        Dispatch.once()

        assert [["cancelled"]] =
                 query("SELECT state FROM cdc_trigger_intents WHERE backfill=$1::text::uuid", [
                   pending
                 ]).rows
      after
        Supervisor.stop(workers)
      end
    after
      Supervisor.stop(pid)
    end
  end

  defp options(bot), do: [lock_version: bot.lock_version, reason: "Review"]
end
