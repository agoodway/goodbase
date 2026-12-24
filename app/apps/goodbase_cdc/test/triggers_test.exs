defmodule GoodBase.CDC.TriggersTest do
  use ExUnit.Case, async: false
  import GoodBase.CDC
  import GoodBase.AuthorizationFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Authorization.Catalog
  alias GoodBase.CDC.{Manifest, Reader, Triggers}
  alias GoodBase.CDC.Triggers.{Access, Backfill, Dispatch, Rules}
  alias GoodBase.Repo
  alias GoodBase.Workloads
  alias PgFlow.Worker.Bootstrap

  defmodule Views do
    def key, do: "routines"
    def name, do: "Routines"

    def permissions,
      do: [
        %GoodBase.Authorization.Permission{
          name: "routines:view",
          description: "View",
          default_roles: []
        }
      ]
  end

  defmodule Job do
    use PgFlow.Job
    @job queue: :cdc_test_job, max_attempts: 3, base_delay: 30, timeout: 60
    perform do
      fn _, ctx -> Dispatch.step(__MODULE__, ctx) end
    end

    def cdc_schema, do: %{"id" => :integer, "revision" => :integer}
    def cdc_batch(_, nil, _), do: {[%{"id" => 3, "revision" => 1}], nil}
    def cdc_authorized?(_, input), do: input["id"] > 0

    def cdc_perform(_, _, _, key) do
      send(Process.whereis(:trigger_test), {:effect, key})
      :ok
    end
  end

  defmodule Flow do
    use PgFlow.Flow
    @flow queue: :cdc_test_flow, max_attempts: 3, base_delay: 30, timeout: 60
    step :first do
      fn _, ctx -> Dispatch.step(__MODULE__, ctx) end
    end

    step :second, depends_on: [:first] do
      fn _, ctx -> Dispatch.step(__MODULE__, ctx) end
    end

    defdelegate cdc_schema(), to: Job
    defdelegate cdc_authorized?(scope, input), to: Job

    def cdc_perform(step, scope, input, key) do
      if step == :first do
        Repo.after_commit(fn ->
          send(Process.whereis(:trigger_test), {:committed, self()})

          receive do
            :resume -> :ok
          after
            5000 -> raise "timeout"
          end
        end)
      end

      Job.cdc_perform(step, scope, input, key)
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

  setup context do
    if context[:workload] do
      # The plugin runtime restarts the supervisor that boot/2 stops, after a backoff.
      on_exit(fn -> eventually(fn -> Process.whereis(GoodBase.CDC.Supervisor) end) end)
      env(:goodbase, :selected_workloads, Application.fetch_env!(:goodbase, :selected_workloads))
      env(:goodbase, :workload_selector, nil)
    end

    env(
      :goodbase,
      :extra_permission_features,
      Keyword.put(
        Application.get_env(:goodbase, :extra_permission_features, []),
        :cdc,
        GoodBase.CDC.Permissions
      )
    )

    unless "routines:view" in Catalog.names() do
      env(
        :goodbase,
        :extra_permission_features,
        Keyword.put(Application.get_env(:goodbase, :extra_permission_features, []), :views, Views)
      )
    end

    env(:goodbase, PgFlow, repo: Repo, jobs: [Job], flows: [Flow])
    name = "tickets_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    table = "public." <> name

    rule = [
      version: :rand.uniform(2_000_000_000),
      table: table,
      operations: [:insert],
      target: {:job, Job},
      permission: "cdc:view",
      input: %{"id" => {:after, "id"}, "revision" => {:after, "revision"}},
      revision_key: ["id", "revision"],
      writes: ["public.search"],
      serialize_by: "id"
    ]

    flow =
      Keyword.merge(Keyword.delete(rule, :revision_key),
        target: {:flow, Flow},
        visibility: :owner,
        expose: [:status]
      )

    env(:goodbase_cdc, Triggers, enabled: true, mode: :live, rules: [index: rule, review: flow])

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

  test "projection distinguishes null, missing and wrong type", %{rule: rule} do
    r = Keyword.put(rule, :transition, {"status", nil, "open"})

    assert {:match, %{"id" => 1}} =
             Rules.project(r, %{"id" => 1, "revision" => 1, "status" => "open"}, %{
               "status" => nil
             })

    assert :unavailable = Rules.project(r, %{"id" => 1, "revision" => 1, "status" => "open"}, %{})
    assert :invalid = Rules.project(rule, %{"id" => "1", "revision" => 1}, %{})

    assert :skip =
             Rules.project(r, %{"id" => 1, "revision" => 1, "status" => "open"}, %{
               "status" => "open"
             })
  end

  test "invalid routes, cycles, paid targets and separate Repos fail closed", %{
    rule: r,
    opts: opts
  } do
    assert :ok = Manifest.routes!(opts)
    env(:goodbase, PgFlow, repo: OtherRepo)
    assert :disabled = Dispatch.once()

    for change <- [
          [writes: [r[:table]]],
          [budget: []],
          [equals: %{"secret" => nil}],
          [target: {:action, Job}],
          [transition: {"id", 1, 2}]
        ] do
      Application.put_env(:goodbase_cdc, Triggers,
        enabled: true,
        rules: [index: Keyword.merge(r, change)]
      )

      assert_raise ArgumentError, fn -> Manifest.routes!(opts) end
    end
  end

  defp eventually(fun, n \\ 100)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, n) do
    unless fun.() do
      Process.sleep(100)
      eventually(fun, n - 1)
    end
  end

  defp boot(selector, opts) do
    Application.put_env(:goodbase, :workload_selector, selector)
    Workloads.configure!()
    Application.put_env(:goodbase_cdc, GoodBase.CDC, opts)

    case Process.whereis(GoodBase.CDC.Supervisor) do
      pid when is_pid(pid) -> Supervisor.stop(pid, :normal)
      nil -> :ok
    end

    {:ok, sup} = GoodBase.CDC.Supervisor.start_link(Workloads.enabled?(:goodbase_cdc))

    on_exit(:stop_cdc, fn ->
      try do
        if Process.alive?(sup), do: Supervisor.stop(sup, :normal)
      catch
        :exit, _ -> :ok
      end
    end)

    for {id, pid, _, _} <- Supervisor.which_children(sup) do
      assert is_pid(pid)
      id
    end
  end

  @tag :workload
  test "selection preserves the CDC and reader switches", %{opts: opts} do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    assert [] == boot("none", opts)
    assert [] == boot("all", enabled: false)

    children = boot("goodbase_cdc", Keyword.put(opts, :reader, false))
    assert Enum.sort(children) == [GoodBase.CDC.Monitor, GoodBase.CDC.Poller, Dispatch]
  end

  @tag :workload
  @tag :logical
  test "only a selected CDC reader consumes a committed insert",
       %{name: name, table: table} = ctx do
    opts = logical_fixture(ctx)
    Manifest.register!(opts)
    assert [] == boot("none", opts)
    query("INSERT INTO #{table}(account_id,id) VALUES (gen_random_uuid(),1)")

    assert [[false]] ==
             query("SELECT active FROM pg_replication_slots WHERE slot_name=$1", [name]).rows

    assert [] == query("SELECT FROM cdc_changes WHERE stream=$1", [name]).rows

    assert Reader in boot("goodbase_cdc", opts)

    eventually(fn ->
      query("SELECT count(*) FROM cdc_changes WHERE stream=$1", [name]).rows == [[1]]
    end)
  end

  defp logical_fixture(%{name: name, table: table, opts: opts}) do
    Sandbox.mode(Repo, :auto)

    on_exit(fn ->
      query(
        "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name=$1 AND NOT active",
        [name]
      )

      query("DROP PUBLICATION IF EXISTS #{name}")
      query("DROP TABLE IF EXISTS #{table}")
      query("ALTER TABLE cdc_trigger_executions DROP CONSTRAINT IF EXISTS #{name}")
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
    opts
  end

  @tag :logical
  test "delayed activation, atomic enqueue, bound effects and revocation",
       %{name: name, table: table} = ctx do
    Process.register(self(), :trigger_test)
    opts = logical_fixture(ctx)

    for mod <- [Job, Flow],
        do: {:ok, _} = Bootstrap.prepare(Repo, mod.__pgflow_definition__())

    Manifest.register!(opts)

    %{account: a, user: u} =
      member_with_custom_role(permissions: ~w(cdc:manage cdc:view cdc:replay routines:view))

    scope = account_scope_fixture(u, a)
    principal = {:membership, scope.account_user.id}

    insert = fn i ->
      query("INSERT INTO #{table}(account_id,id) VALUES ($1::text::uuid,$2)", [a.id, i])
    end

    insert.(1)
    assert {:error, :unsupported} = Triggers.grant(scope, "index", {:service_account, u.id})

    assert {:ok, {index, review}} =
             Repo.transaction(fn ->
               {:ok, index} = Triggers.grant(scope, "index", principal)
               {:ok, review} = Triggers.grant(scope, "review", principal)
               insert.(2)
               {index, review}
             end)

    insert.(3)
    {:ok, pid} = Reader.connect!(opts)
    Process.unlink(pid)

    try do
      eventually(fn ->
        query("SELECT count(*) FROM cdc_trigger_decisions WHERE stream=$1", [name]).rows == [[3]]
      end)

      assert [[3], [3]] =
               query(
                 "SELECT (input->>'id')::int FROM cdc_trigger_intents WHERE account_id=$1::text::uuid",
                 [a.id]
               ).rows

      settings = Rules.settings()

      for {opts, reason, id} <- [
            {[mode: :observe], "observed", 7},
            {[limits: [matches_per_change: 1]], "fanout", 8}
          ] do
        Application.put_env(:goodbase_cdc, Triggers, Keyword.merge(settings, opts))
        insert.(id)

        eventually(fn ->
          query(
            "SELECT result FROM cdc_trigger_decisions WHERE stream=$1 AND result->>'index'=$2",
            [name, reason]
          ).rows == [[%{"index" => reason, "review" => reason}]]
        end)
      end

      Application.put_env(:goodbase_cdc, Triggers, settings)

      assert [[2]] =
               query("SELECT count(*) FROM cdc_trigger_intents WHERE account_id=$1::text::uuid", [
                 a.id
               ]).rows

      query("ALTER TABLE cdc_trigger_executions ADD CONSTRAINT #{name} CHECK(false) NOT VALID")
      before = runs()
      assert [:failed] = Dispatch.once()

      query(
        "UPDATE cdc_trigger_intents SET due=now() WHERE failures=0 AND account_id=$1::text::uuid",
        [a.id]
      )

      assert [:failed] = Dispatch.once()
      assert runs() == before

      assert [[2]] =
               query(
                 "SELECT count(*) FROM cdc_trigger_intents WHERE account_id=$1::text::uuid AND failures=1",
                 [a.id]
               ).rows

      [[dead]] =
        query(
          "UPDATE cdc_trigger_intents SET state='dead' WHERE account_id=$1::text::uuid AND rule='index' RETURNING id::text",
          [a.id]
        ).rows

      assert {:ok, ^dead} = Access.replay(scope, dead)
      assert {:error, :not_found} = Access.replay(scope, dead)
      query("ALTER TABLE cdc_trigger_executions DROP CONSTRAINT #{name}")
      query("UPDATE cdc_trigger_intents SET due=now() WHERE account_id=$1::text::uuid", [a.id])
      settings = Rules.settings()
      Application.put_env(:goodbase_cdc, Triggers, Keyword.put(settings, :limits, active: 1))
      1..4 |> Task.async_stream(fn _ -> Dispatch.once() end) |> Stream.run()
      assert runs() == before + 1
      Application.put_env(:goodbase_cdc, Triggers, settings)

      query(
        "UPDATE cdc_trigger_intents SET due=now() WHERE state='pending' AND account_id=$1::text::uuid",
        [a.id]
      )

      assert [{:ok, _}] = Dispatch.once()
      assert runs() == before + 2

      assert {:ok, [%{execution_id: visible, status: "running"} = summary]} =
               Access.list_summaries(scope)

      assert map_size(summary) == 2
      assert {:ok, ^summary} = Access.fetch_summary(scope, visible)

      %{account: other, user: peer} =
        member_with_custom_role(permissions: ~w(cdc:manage cdc:view cdc:replay routines:view))

      assert {:error, :not_found} =
               Access.fetch_summary(account_scope_fixture(peer, other), visible)

      for [rule, id, run] <-
            query(
              "SELECT i.rule,e.id::text,e.run_id::text FROM cdc_trigger_executions e JOIN cdc_trigger_intents i ON i.id=e.intent WHERE i.account_id=$1::text::uuid",
              [a.id]
            ).rows do
        mod = if rule == "index", do: Job, else: Flow

        ctx = %PgFlow.Context{
          repo: Repo,
          run_id: run,
          step_slug: hd(mod.__pgflow_definition__().steps).slug,
          attempt: 1,
          task_index: 0,
          flow_input: %{"execution_id" => id}
        }

        Dispatch.step(mod, %{ctx | run_id: Ecto.UUID.generate()})
        refute_received {:effect, _}
        Dispatch.step(mod, ctx)
        refute_received {:effect, _}
      end

      {:ok, workers} =
        PgFlow.start_link(
          repo: Repo,
          cron_backend: :disabled,
          jobs: [Job],
          flows: [Flow],
          signal_strategy: :polling
        )

      try do
        assert_receive {:committed, worker}, 8000
        {:ok, _} = Triggers.revoke(scope, review)
        send(worker, :resume)
        assert_receive {:effect, _}, 5000
        assert_receive {:effect, _}, 5000

        eventually(fn ->
          query(
            "SELECT count(*) FROM cdc_trigger_executions e JOIN cdc_trigger_intents i ON i.id=e.intent JOIN pgflow.runs p ON p.run_id=e.run_id WHERE i.account_id=$1::text::uuid AND p.status='completed'",
            [a.id]
          ).rows == [[2]]
        end)

        refute_received {:effect, _}
        {:ok, scan} = Backfill.start(scope, "index")
        Backfill.poll()
        assert {:ok, %{state: "done", processed: 1}} = Backfill.progress(scope, scan)
        Dispatch.reconcile()
        assert [{:ok, _}] = Dispatch.once()

        eventually(fn ->
          Dispatch.reconcile()

          query("SELECT state FROM cdc_trigger_intents WHERE backfill=$1::text::uuid", [scan]).rows ==
            [["duplicate"]]
        end)

        refute_received {:effect, _}
        {:ok, cancelled} = Backfill.start(scope, "index")
        Backfill.poll()
        assert {:ok, ^cancelled} = Backfill.cancel(scope, cancelled)
        assert [] = Dispatch.once()
        {:ok, _} = Triggers.revoke(scope, index)
      after
        Supervisor.stop(workers)
      end

      Dispatch.reconcile()
      Dispatch.reconcile()

      assert [["complete"], ["denied"]] =
               query(
                 "SELECT state FROM cdc_trigger_intents WHERE account_id=$1::text::uuid AND backfill IS NULL ORDER BY state",
                 [a.id]
               ).rows

      insert.(4)
      {:ok, generation} = Triggers.grant(scope, "index", principal)
      assert generation != index

      Repo.transaction(fn ->
        insert.(5)
        insert.(6)
      end)

      eventually(fn ->
        query("SELECT count(*) FROM cdc_trigger_intents WHERE grant_id=$1::text::uuid", [
          generation
        ]).rows == [[2]]
      end)

      assert [[5], [6]] =
               query(
                 "SELECT (input->>'id')::int FROM cdc_trigger_intents WHERE grant_id=$1::text::uuid ORDER BY 1",
                 [generation]
               ).rows

      query("UPDATE account_users SET locked_at=now() WHERE id=$1::text::uuid", [
        scope.account_user.id
      ])

      Dispatch.once()
      Dispatch.once()

      assert [[2]] =
               query(
                 "SELECT count(*) FROM cdc_trigger_intents WHERE grant_id=$1::text::uuid AND state='cancelled'",
                 [generation]
               ).rows

      assert {:error, :not_found} = Access.fetch_summary(scope, visible)
    after
      Supervisor.stop(pid)
    end
  end

  defp runs,
    do:
      query("SELECT run_id FROM pgflow.runs WHERE flow_slug IN ('cdc_test_job','cdc_test_flow')").num_rows
end
