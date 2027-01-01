defmodule GoodBase.Observability.StorageMatrixTest do
  # Every storage mode, in process. Each mode is
  # provisioned, migrated through the release and Mix entry points, fenced,
  # restored, written by the collector and drained by retention. Migrations
  # commit, so the primary runs outside the SQL sandbox and each test drops what
  # it created.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Features, Observability, Repo, TestEnv}
  alias GoodBase.Observability.{Batch, Collector, Release, Retention, Storage, Writer}
  alias GoodBase.Observability.Repo, as: MetricsRepo
  alias Mix.Tasks.Goodbase.Observability, as: ObservabilityTask

  @moduletag :capture_log
  @schema "goodbase_observability"
  @original 20_261_227_000_000
  @versions [[@original], [20_261_227_000_100], [20_261_227_000_300], [20_261_227_000_500]]
  @env ~w(OBSERVABILITY_STORAGE OBSERVABILITY_DATABASE_URL OBSERVABILITY_TARGET_ID OBSERVABILITY_EPOCH)
  @history ~w(minutes collectors invalidations receipts)

  setup do
    refute Process.whereis(MetricsRepo)
    Sandbox.mode(Repo, :auto)
    # Each migration run loads the migration files again.
    conflicts = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)
    on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, conflicts) end)

    for name <- @env do
      old = System.get_env(name)
      System.delete_env(name)
      on_exit(fn -> if old, do: System.put_env(name, old), else: System.delete_env(name) end)
    end

    TestEnv.put_env_on_exit(:goodbase_observability, Observability, enabled: false)
    TestEnv.put_env_on_exit(:goodbase_observability, MetricsRepo, [])
    TestEnv.put_env_on_exit(:goodbase_web, GoodBaseWeb.Telemetry, enabled: true)
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    Features.publish!()

    primary = Repo.config()[:database]
    metrics = "goodbase_obs_matrix_#{System.unique_integer([:positive])}"
    drop = "DROP SCHEMA IF EXISTS #{@schema} CASCADE"
    sql(primary, drop)
    sql("postgres", "CREATE DATABASE #{metrics}")

    on_exit(fn ->
      Mix.shell(shell)
      sql(primary, drop)
      sql("postgres", "DROP DATABASE IF EXISTS #{metrics} WITH (FORCE)")
      Sandbox.mode(Repo, :manual)
    end)

    %{primary: primary, metrics: metrics}
  end

  for mode <- ~w(shared pool database) do
    test "#{mode} storage is pinned, migrated, fenced, collected and drained", ctx do
      mode = unquote(mode)

      {db, other} =
        if mode == "database", do: {ctx.metrics, ctx.primary}, else: {ctx.primary, ctx.metrics}

      {id, epoch} = provision(ctx, mode)

      # Another target's IDs are refused before anything is created.
      System.put_env("OBSERVABILITY_TARGET_ID", epoch)
      assert_raise RuntimeError, ~r/belongs to another target/, &Release.migrate/0
      System.put_env("OBSERVABILITY_TARGET_ID", id)
      assert Release.status() == :pending
      ObservabilityTask.run(["status"])
      assert_received {:mix_shell, :info, ["pending"]}
      assert sql(db, "SELECT to_regclass('#{@schema}.schema_migrations') IS NULL") == [[true]]

      assert Release.migrate() == :ok
      assert ObservabilityTask.run(["migrate"]) == :ok
      assert Release.verify() == :ok
      assert ObservabilityTask.run(["verify"]) == :ok
      assert versions(db) == @versions

      assert sql(
               db,
               "SELECT target_id::text, epoch::text, version, fenced FROM #{@schema}.storage_info"
             ) ==
               [[id, epoch, 1, false]]

      assert sql(other, "SELECT to_regnamespace('#{@schema}') IS NULL") == [[true]]
      versions = Enum.map_join(@versions, ",", &hd/1)

      assert sql(
               ctx.primary,
               "SELECT count(*) FROM public.schema_migrations WHERE version IN (#{versions})"
             ) ==
               [[0]]

      assert sql(db, """
             SELECT count(*) FROM information_schema.columns WHERE table_schema = '#{@schema}'
               AND column_name IN ('account_id', 'incident_id', 'evidence', 'invite')
             """) == [[0]]

      assert sql(ctx.metrics, """
             SELECT to_regclass('public.schema_migrations') IS NULL AND to_regclass('public.accounts') IS NULL
             """) == [[true]]

      fences(db, epoch)
      constraints(db, epoch)
      collect(mode, db)
      drain(db)
    end
  end

  test "a separate database that is the app's own is refused", ctx do
    {id, epoch} = provision(ctx, "database")
    sql(ctx.primary, "CREATE SCHEMA #{@schema}")
    sql(ctx.primary, "COMMENT ON SCHEMA #{@schema} IS '#{@schema}:#{id}:#{epoch}'")
    System.put_env("OBSERVABILITY_DATABASE_URL", url(ctx.primary))
    assert Release.status() == :wrong_target
    assert_raise RuntimeError, ~r/belongs to another target/, &Release.migrate/0

    assert sql(
             ctx.primary,
             "SELECT count(*) FROM pg_class WHERE relnamespace = '#{@schema}'::regnamespace"
           ) == [[0]]
  end

  test "a foreign migration ledger is refused and left alone", ctx do
    provision(ctx, "pool")

    sql(
      ctx.primary,
      "CREATE TABLE #{@schema}.schema_migrations (version bigint PRIMARY KEY, inserted_at timestamp)"
    )

    sql(ctx.primary, "INSERT INTO #{@schema}.schema_migrations (version) VALUES (42)")
    assert_raise RuntimeError, ~r/doesn't recognize/, &Release.migrate/0
    assert versions(ctx.primary) == [[42]]
  end

  test "a target on its first migration fails verification until migrated", ctx do
    provision(ctx, "shared")
    path = Application.app_dir(:goodbase_observability, "priv/observability/migrations")

    {:ok, [@original], _} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        Ecto.Migrator.run(repo, path, :up, to: @original, prefix: @schema, log: false)
      end)

    assert versions(ctx.primary) == [[@original]]
    assert_raise RuntimeError, ~r/needs its migrations/, &Release.verify/0
    assert Release.migrate() == :ok
    assert versions(ctx.primary) == @versions
  end

  test "verify accepts a later migration but not a missing key or index", ctx do
    provision(ctx, "database")
    assert Release.migrate() == :ok
    db = ctx.metrics

    sql(db, "INSERT INTO #{@schema}.schema_migrations (version) VALUES (20261227000600)")
    assert sql(db, "SELECT version FROM #{@schema}.storage_info") == [[1]]
    assert Release.verify() == :ok
    sql(db, "DELETE FROM #{@schema}.schema_migrations WHERE version = 20261227000600")

    sql(db, "ALTER TABLE #{@schema}.minutes DROP CONSTRAINT minutes_pkey")
    assert_raise RuntimeError, ~r/doesn't recognize/, &Release.verify/0

    sql(db, """
    ALTER TABLE #{@schema}.minutes ADD PRIMARY KEY
      (epoch, minute, collector_id, metric, subject, outcome, revision, layout)
    """)

    assert Release.verify() == :ok
    sql(db, "DROP INDEX #{@schema}.minutes_metric_subject_minute_collector_id_index")
    assert_raise RuntimeError, ~r/doesn't recognize/, &Release.verify/0

    sql(db, """
    CREATE INDEX minutes_metric_subject_minute_collector_id_index
      ON #{@schema}.minutes (metric, subject, minute, collector_id)
    """)

    assert Release.verify() == :ok
  end

  test "a fenced or moved target stops every writer and keeps its rows", ctx do
    {_, epoch} = provision(ctx, "database")
    assert Release.migrate() == :ok
    db = ctx.metrics
    start_storage(false)
    [[minute]] = sql(db, "SELECT date_trunc('minute', now(), 'UTC') - interval '2 minutes'")
    assert :ok = Batch.persist(heartbeat(minute))
    rows = snapshot(db)

    assert {:ok, :held} =
             Storage.write_transaction(fn repo ->
               contender =
                 Task.async(fn ->
                   MetricsRepo.query(
                     "SELECT singleton FROM #{@schema}.storage_info FOR UPDATE NOWAIT"
                   )
                 end)

               assert {:error, %{postgres: %{code: :lock_not_available}}} = Task.await(contender)
               assert repo == MetricsRepo
               {:ok, :held}
             end)

    reject = fn _ -> flunk("a fenced transaction ran its callback") end
    sql(db, "UPDATE #{@schema}.storage_info SET fenced = true")
    assert {:error, :fenced} = Storage.write_transaction(reject)
    assert {:error, :fenced} = Batch.persist(heartbeat(DateTime.add(minute, 60)))
    send(Storage, :verify)
    assert %{status: :fenced, retrying: true} = Storage.health()
    refute Storage.repo()
    refute Process.whereis(Collector)
    refute Process.whereis(Writer)
    assert Release.status() == :fenced

    # Only a test clears a fence. A moved epoch then stops the next write.
    sql(db, "UPDATE #{@schema}.storage_info SET fenced = false")
    send(Storage, :verify)
    assert %{status: :ready} = Storage.health()
    sql(db, "UPDATE #{@schema}.storage_info SET epoch = gen_random_uuid()")
    assert {:error, :wrong_target} = Storage.write_transaction(reject)
    assert {:error, :wrong_target} = Batch.persist(heartbeat(DateTime.add(minute, 60)))
    sql(db, "UPDATE #{@schema}.storage_info SET epoch = '#{epoch}'")
    assert snapshot(db) == rows
    assert_counters(db)
  end

  test "a fence stops collection and is logged once, and lifting it resumes", ctx do
    provision(ctx, "database")
    assert Release.migrate() == :ok
    start_storage(true)
    assert is_pid(Process.whereis(Collector))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        sql(ctx.metrics, "UPDATE #{@schema}.storage_info SET fenced = true")

        for _ <- 1..2 do
          send(Storage, :verify)
          assert %{status: :fenced, retrying: true} = Storage.health()
          refute Process.whereis(Collector)
          refute Process.whereis(Writer)
        end
      end)

    assert [_] = Regex.scan(~r/Observability storage: fenced/, log)
    sql(ctx.metrics, "UPDATE #{@schema}.storage_info SET fenced = false")
    send(Storage, :verify)
    assert %{status: :ready, retrying: false} = Storage.health()
    assert is_pid(Process.whereis(Collector))
    assert is_pid(Process.whereis(Writer))
  end

  defp provision(ctx, mode) do
    {id, epoch} = {Ecto.UUID.generate(), Ecto.UUID.generate()}
    db = if mode == "database", do: ctx.metrics, else: ctx.primary
    # The schema comment is compared case-insensitively.
    pin = if mode == "database", do: String.upcase("#{id}:#{epoch}"), else: "#{id}:#{epoch}"
    sql(db, "CREATE SCHEMA #{@schema}")
    sql(db, "COMMENT ON SCHEMA #{@schema} IS '#{@schema}:#{pin}'")

    System.put_env(%{
      "OBSERVABILITY_STORAGE" => mode,
      "OBSERVABILITY_TARGET_ID" => id,
      "OBSERVABILITY_EPOCH" => epoch
    })

    if mode == "database", do: System.put_env("OBSERVABILITY_DATABASE_URL", url(ctx.metrics))
    {id, epoch}
  end

  defp fences(db, epoch) do
    sql(db, "UPDATE #{@schema}.storage_info SET fenced = true")
    assert_raise RuntimeError, ~r/This target is fenced/, &Release.migrate/0
    sql(db, "UPDATE #{@schema}.storage_info SET fenced = false, version = 2")
    assert_raise RuntimeError, ~r/doesn't recognize/, &Release.verify/0
    sql(db, "UPDATE #{@schema}.storage_info SET version = 1, epoch = gen_random_uuid()")
    assert_raise RuntimeError, ~r/belongs to another target/, &Release.migrate/0
    sql(db, "UPDATE #{@schema}.storage_info SET epoch = '#{epoch}'")
    assert Release.verify() == :ok
  end

  defp constraints(db, epoch) do
    sql(db, """
    INSERT INTO #{@schema}.minutes (epoch, minute, collector_id, metric, subject, outcome, revision)
    VALUES ('#{epoch}', date_trunc('minute', now()), gen_random_uuid(), 'operation', 'members.invite', 'success', 1)
    """)

    for assignment <- [
          "count = -1",
          "timed_count = 1",
          "minute = minute + interval '1 second'",
          "subject = repeat('a', 81)",
          "bins = ARRAY[0]",
          "bins[1] = NULL",
          "bins[1] = -1",
          "bins[1] = 1"
        ] do
      assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
               query(db, "UPDATE #{@schema}.minutes SET #{assignment}"),
             assignment
    end

    sql(db, "DELETE FROM #{@schema}.minutes")
  end

  # Collection runs on the mode's repo, and a normal shutdown writes the open minute.
  defp collect(mode, db) do
    for round <- 1..2 do
      start_storage(true)
      expected = if mode == "shared", do: Repo, else: MetricsRepo
      assert Storage.repo() == expected
      assert is_pid(Process.whereis(Collector))
      assert is_pid(Process.whereis(Writer))
      assert is_nil(Process.whereis(MetricsRepo)) == (mode == "shared")

      :telemetry.execute([:goodbase, :operation, :stop], %{duration: 1}, %{
        name: "members.invite",
        version: 1,
        revision: 1,
        impersonating?: false,
        outcome: :success
      })

      stop_supervised!(Observability)
      refute Process.whereis(MetricsRepo)
      assert_counters(db)

      # The first round's rows expire before the second round writes.
      if round == 1 do
        assert sql(
                 db,
                 "SELECT sum(count)::bigint FROM #{@schema}.minutes WHERE metric = 'operation'"
               ) == [[1]]

        expire(db)
      end
    end
  end

  # Retention deletes what expired, keeps every other row as it was, and the
  # counters return to zero once everything has expired.
  defp drain(db) do
    retained = snapshot(db, true)
    assert retained.minutes != []
    start_storage(false)
    assert {:ok, deleted} = Retention.cleanup()
    assert deleted > 0
    assert {:ok, 0} = Retention.cleanup()
    assert snapshot(db) == retained
    assert_counters(db)

    expire(db)
    assert {:ok, _} = Retention.cleanup()
    assert {:ok, 0} = Retention.cleanup()

    for table <- @history,
        do: assert(sql(db, "SELECT count(*) FROM #{@schema}.#{table}") == [[0]])

    assert sql(db, "SELECT minute_rows, live_bytes FROM #{@schema}.capacity") == [[0, 0]]
    assert %{status: :ok, minute_rows: 0, live_bytes: 0} = Retention.health()
    stop_supervised!(Observability)
  end

  defp expire(db) do
    for {table, column} <- [minutes: :minute, collectors: :updated_at, receipts: :inserted_at],
        do: sql(db, "UPDATE #{@schema}.#{table} SET #{column} = #{column} - interval '8 days'")

    sql(db, """
    UPDATE #{@schema}.invalidations
    SET start_minute = start_minute - interval '8 days', end_minute = end_minute - interval '8 days'
    """)
  end

  # Admission counts every minute row, and the triggers charge each kept record.
  defp assert_counters(db) do
    assert sql(db, """
           SELECT c.minute_rows = (SELECT count(*) FROM #{@schema}.minutes),
                  c.live_bytes = c.minute_rows * 2048
                    + (SELECT count(*) * 2048 FROM #{@schema}.collectors)
                    + (SELECT count(*) * 512 FROM #{@schema}.receipts)
                    + (SELECT count(*) * 512 FROM #{@schema}.invalidations)
           FROM #{@schema}.capacity c
           """) == [[true, true]],
           "capacity counters disagree: #{inspect(sql(db, "SELECT minute_rows, live_bytes FROM #{@schema}.capacity"))}"
  end

  # Every history row by table, or only those younger than a day.
  defp snapshot(db, recent? \\ false) do
    ages = %{
      "minutes" => "minute",
      "collectors" => "updated_at",
      "invalidations" => "end_minute",
      "receipts" => "inserted_at"
    }

    for table <- @history, into: %{} do
      where = if recent?, do: "#{ages[table]} >= now() - interval '1 day'", else: "true"
      rows = sql(db, "SELECT md5(t::text) FROM #{@schema}.#{table} t WHERE #{where} ORDER BY 1")
      {String.to_atom(table), rows}
    end
  end

  defp start_storage(enabled) do
    TestEnv.put_env_on_exit(:goodbase_observability, Observability, enabled: enabled)
    start_supervised!({Observability, %{}})
    await_ready(100)
  end

  defp await_ready(0),
    do: flunk("observability storage did not become ready: #{inspect(Storage.health())}")

  defp await_ready(n) do
    unless Storage.repo() do
      Process.sleep(50)
      await_ready(n - 1)
    end
  end

  defp heartbeat(minute) do
    Batch.new(
      %{
        minute: minute,
        collector_id: Ecto.UUID.generate(),
        build_id: "matrix",
        operations: [{"members.invite", 1}],
        rows: [],
        coverage: :complete
      },
      []
    )
  end

  defp versions(db),
    do: sql(db, "SELECT version FROM #{@schema}.schema_migrations ORDER BY version")

  defp url(database) do
    config = Repo.config()
    password = URI.encode_www_form(to_string(config[:password]))

    "postgres://#{config[:username]}:#{password}@#{config[:hostname] || "localhost"}:#{config[:port] || 5432}/#{database}"
  end

  defp sql(db, statement) do
    {:ok, %{rows: rows}} = query(db, statement)
    rows
  end

  defp query(db, statement) do
    opts =
      Repo.config()
      |> Keyword.take([:hostname, :port, :username, :password, :socket_dir])
      |> Keyword.put(:database, db)

    {:ok, conn} = Postgrex.start_link(opts)

    try do
      Postgrex.query(conn, statement, [])
    after
      GenServer.stop(conn)
    end
  end
end
