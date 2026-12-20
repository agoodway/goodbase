defmodule GoodBase.CDC.LogicalTest do
  use ExUnit.Case, async: false
  import GoodBase.CDC
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.CDC.{Dispatcher, Health, Manifest, Reader}
  alias GoodBase.Repo
  alias WalEx.Replication.Server
  @moduletag :logical

  def recovery, do: :manual
  def validate!(_, _), do: :ok

  def deliver(change, route) do
    send(Process.whereis(:cdc_test), {change, route})
    :ok
  end

  defp eventually(fun, n \\ 200)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, n) do
    unless fun.() do
      Process.sleep(100)
      eventually(fun, n - 1)
    end
  end

  def observe(event, _, _, parent), do: send(parent, List.last(event))

  def interrupt(_, _, _, handler) do
    :telemetry.detach(handler)

    Repo.after_commit(fn ->
      send(Process.whereis(:cdc_test), :interrupted)
      raise "lost feedback"
    end)
  end

  test "logical reader survives a failed batch and preserves projections and ordinals" do
    Sandbox.mode(Repo, :auto)
    Process.register(self(), :cdc_test)
    suffix = Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    name = "orders_" <> suffix
    table = "public." <> name
    slot = "slot_" <> suffix
    conn = connection()

    rule = [
      fields: ["id", "amount", "status"],
      routes: [
        audit: [fields: ["id", "amount"], ordering: {:key, [:id]}],
        other: [fields: ["status"]]
      ]
    ]

    spec = [
      account_column: "account_id",
      key: ["id"],
      operations: [update: rule, delete: [fields: [], routes: [other: [fields: []]]]]
    ]

    opts = [
      connection: conn,
      stream: name,
      publication: name,
      slot_name: slot,
      destinations: [audit: __MODULE__, other: __MODULE__],
      tables: %{table => spec}
    ]

    prev = Application.fetch_env!(:goodbase_cdc, GoodBase.CDC)
    Application.put_env(:goodbase_cdc, GoodBase.CDC, opts)

    on_exit(fn ->
      Application.put_env(:goodbase_cdc, GoodBase.CDC, prev)

      query(
        "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name=$1 AND NOT active",
        [slot]
      )

      query("DROP PUBLICATION IF EXISTS #{name}")
      query("DROP TABLE IF EXISTS #{table}")
      query("ALTER TABLE cdc_work DROP CONSTRAINT IF EXISTS #{name}")
      query("DELETE FROM cdc_changes WHERE stream=$1", [name])
      query("DELETE FROM cdc_receipts WHERE stream=$1", [name])
      query("DELETE FROM cdc_streams WHERE stream=$1", [name])
      Sandbox.mode(Repo, :manual)
    end)

    query(
      "CREATE TABLE #{table}(id int primary key,account_id uuid not null,amount numeric,status text,secret text)"
    )

    query("CREATE UNIQUE INDEX #{name}_key ON #{table}(account_id,id)")
    query("CREATE PUBLICATION #{name} FOR TABLE #{table} WITH (publish='insert,update,delete')")
    query("SELECT pg_create_logical_replication_slot($1,'pgoutput')", [slot])
    assert_raise MatchError, fn -> Manifest.register!(opts) end
    query("ALTER TABLE #{table} REPLICA IDENTITY USING INDEX #{name}_key")
    query("ALTER TABLE cdc_work ADD CONSTRAINT #{name} CHECK(stream <> '#{name}' OR ordinal<>2)")
    {:ok, pid} = Reader.connect!(opts)
    Process.unlink(pid)

    try do
      eventually(fn ->
        query("select active from pg_replication_slots where slot_name=$1", [slot]).rows == [
          [true]
        ]
      end)

      assert [[true]] =
               query(
                 "SELECT ssl FROM pg_stat_ssl JOIN pg_replication_slots ON active_pid=pid WHERE slot_name=$1",
                 [slot]
               ).rows

      assert_raise MatchError, fn -> Manifest.register!(opts) end
      assert %{inactive: nil} = Health.sample(opts, nil)

      Repo.transaction(fn ->
        query("INSERT INTO #{table} VALUES (2,gen_random_uuid(),1,null,'rollback')")
        Repo.rollback(:cancel)
      end)

      handler = make_ref()

      :telemetry.attach_many(
        handler,
        [
          [:goodbase, :cdc, :failure],
          [:goodbase, :cdc, :duplicate],
          [:goodbase, :cdc, :reader_unavailable]
        ],
        &__MODULE__.observe/4,
        self()
      )

      on_exit(fn ->
        :telemetry.detach(handler)
        :telemetry.detach(name)
      end)

      Application.put_env(
        :goodbase_cdc,
        GoodBase.CDC,
        Keyword.put(opts, :stream, "other_generation")
      )

      {:ok, bound} =
        Repo.transaction(fn ->
          query("INSERT INTO #{table} VALUES (1,gen_random_uuid(),1,null,'SECRET_SENTINEL')")
          query("UPDATE #{table} SET amount=12345678901234567890.25")
          query("UPDATE #{table} SET status='done'")
          query("SELECT pg_current_wal_insert_lsn()::text").rows |> hd() |> hd()
        end)

      assert_receive :failure, 10_000

      assert [[true]] ==
               query(
                 "SELECT confirmed_flush_lsn <= $2::text::pg_lsn FROM pg_replication_slots WHERE slot_name=$1",
                 [slot, bound]
               ).rows

      assert [] == query("SELECT 1 FROM cdc_receipts WHERE stream=$1", [name]).rows
      :ok = :telemetry.attach(name, [:goodbase, :cdc, :batch], &__MODULE__.interrupt/4, name)
      query("ALTER TABLE cdc_work DROP CONSTRAINT #{name}")
      assert_receive :interrupted, 15_000
      assert_receive :duplicate, 15_000

      eventually(fn ->
        query(
          "SELECT confirmed_flush_lsn > $2::text::pg_lsn FROM pg_replication_slots WHERE slot_name=$1",
          [slot, bound]
        ).rows == [[true]]
      end)

      eventually(fn ->
        query("SELECT count(*) FROM cdc_work WHERE stream=$1", [name]).rows == [[4]]
      end)

      assert [[1]] == query("SELECT excluded FROM cdc_receipts WHERE stream=$1", [name]).rows
      query("delete from #{table}")

      eventually(fn ->
        query("SELECT count(*) FROM cdc_work WHERE stream=$1", [name]).rows == [[5]]
      end)

      parent = self()

      locker =
        Task.async(fn ->
          Repo.transaction(fn ->
            query(
              "SELECT id FROM cdc_work WHERE stream=$1 AND destination='audit' AND ordinal=1 FOR UPDATE",
              [name]
            )

            send(parent, :locked)

            receive do
              :release -> :ok
            end
          end)
        end)

      assert_receive :locked, 2000
      for _ <- 1..3, do: assert(:complete == Dispatcher.once(opts))
      assert :idle == Dispatcher.once(opts)
      send(locker.pid, :release)
      Task.await(locker)
      for _ <- 1..2, do: assert(:complete == Dispatcher.once(opts))

      assert_receive {%{
                        "change_index" => 1,
                        "fields" => %{"amount" => "12345678901234567890.25", "id" => 1} = fields
                      }, _}

      assert map_size(fields) == 2
      assert_receive {%{"change_index" => 1, "fields" => %{"status" => nil}}, _}
      assert_receive {%{"change_index" => 2, "fields" => %{"status" => "done"}}, _}
      assert_receive {%{"operation" => "delete", "fields" => fields}, _}
      assert fields == %{}
      assert :idle = Dispatcher.once(opts)
      query("ALTER PUBLICATION #{name} SET (publish='update,delete')")
      assert %{inactive: nil} = Health.sample(opts, nil)
      assert_received :reader_unavailable

      assert [[true]] =
               query(
                 "SELECT pg_terminate_backend(active_pid) FROM pg_replication_slots WHERE slot_name=$1 AND active",
                 [slot]
               ).rows

      assert_receive :reader_unavailable, 10_000

      assert [[false]] =
               query("SELECT active FROM pg_replication_slots WHERE slot_name=$1", [slot]).rows

      query("ALTER PUBLICATION #{name} SET (publish='insert,update,delete')")

      eventually(fn ->
        query("SELECT active FROM pg_replication_slots WHERE slot_name=$1", [slot]).rows == [
          [true]
        ]
      end)

      started = System.monotonic_time(:millisecond)

      query(
        "INSERT INTO #{table} SELECT i,gen_random_uuid(),1,null,null FROM generate_series(1,500) i"
      )

      query("UPDATE #{table} SET status='ready'")

      eventually(fn ->
        query("SELECT count(*) FROM cdc_work WHERE stream=$1", [name]).rows == [[1005]]
      end)

      elapsed = System.monotonic_time(:millisecond) - started
      IO.puts("500 inserts followed by 500 updates and 1000 work items in #{elapsed} ms")
    after
      Supervisor.stop(pid)
    end

    eventually(fn ->
      query("SELECT active FROM pg_replication_slots WHERE slot_name=$1", [slot]).rows == [
        [false]
      ]
    end)

    Manifest.register!(opts)
    query("SELECT pg_drop_replication_slot($1)", [slot])
    assert_raise MatchError, fn -> Manifest.register!(opts) end
    {:ok, waiting} = Reader.start_replication(opts, conn)
    Process.unlink(waiting)

    try do
      Process.sleep(1400)
      assert Process.alive?(waiting)
      assert %{inactive: since} = Health.sample(opts, nil)
      assert is_integer(since)
      assert_safe_feedback()
      assert [] == query("SELECT FROM pg_replication_slots WHERE slot_name=$1", [slot]).rows
    after
      Supervisor.stop(waiting)
    end
  end

  defmodule Hint do
    def transfer_invalidation?, do: true
    def recovery, do: :snapshot
    def validate!(_, %{"fields" => []}), do: :ok
    def deliver(_, _), do: :ok
  end

  test "FULL transfers suppress ordinary destinations and schema-qualified deletes stay isolated" do
    Sandbox.mode(Repo, :auto)
    suffix = Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    schema = "tenant_" <> suffix
    name = "orders_" <> suffix
    slot = "slot_" <> suffix
    tables = ["public." <> name, schema <> "." <> name]
    rule = [fields: ["id", "status"], routes: [audit: [fields: ["status"]]]]

    spec = [
      account_column: "account_id",
      key: ["id"],
      ownership: :transferable,
      operations: [
        update: Keyword.update!(rule, :routes, &Keyword.put(&1, :live, fields: [])),
        delete: rule
      ]
    ]

    opts = [
      stream: name,
      slot_name: slot,
      publication: name,
      connection: connection(),
      destinations: [audit: __MODULE__, live: Hint],
      tables: Map.new(tables, &{&1, spec})
    ]

    prev = Application.fetch_env!(:goodbase_cdc, GoodBase.CDC)
    Application.put_env(:goodbase_cdc, GoodBase.CDC, opts)

    on_exit(fn ->
      Application.put_env(:goodbase_cdc, GoodBase.CDC, prev)

      query(
        "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name=$1 AND NOT active",
        [slot]
      )

      query("DROP PUBLICATION IF EXISTS #{name}")
      for table <- tables, do: query("DROP TABLE IF EXISTS #{table}")
      query("DROP TYPE IF EXISTS #{schema}.custom")
      query("DROP SCHEMA IF EXISTS #{schema}")
      query("DELETE FROM cdc_changes WHERE stream=$1", [name])
      query("DELETE FROM cdc_receipts WHERE stream=$1", [name])
      query("DELETE FROM cdc_streams WHERE stream=$1", [name])
      Sandbox.mode(Repo, :manual)
    end)

    query("CREATE SCHEMA #{schema}")
    a = Ecto.UUID.generate()
    b = Ecto.UUID.generate()

    for table <- tables do
      query(
        "CREATE TABLE #{table}(id int primary key,account_id uuid not null,status jsonb,secret text)"
      )

      query("ALTER TABLE #{table} REPLICA IDENTITY FULL")
      query("INSERT INTO #{table} VALUES(1,$1::text::uuid,'1.25','SECRET_SENTINEL')", [a])
    end

    query(
      "CREATE PUBLICATION #{name} FOR TABLE #{Enum.join(tables, ",")} WITH (publish='update,delete')"
    )

    query("SELECT pg_create_logical_replication_slot($1,'pgoutput')", [slot])
    [first, second] = tables

    if query("SELECT current_setting('server_version_num')::int >= 150000").rows == [[true]] do
      query("ALTER PUBLICATION #{name} SET TABLE #{first}, TABLES IN SCHEMA #{schema}")
      assert_raise MatchError, fn -> Manifest.register!(opts) end
      query("ALTER PUBLICATION #{name} SET TABLE #{first}, #{second}")
    end

    query("CREATE TYPE #{schema}.custom AS ENUM ('test')")
    query("ALTER TABLE #{first} ADD COLUMN ignored #{schema}.custom")
    assert_raise MatchError, fn -> Manifest.register!(opts) end
    query("ALTER TABLE #{first} DROP COLUMN ignored")
    query("DROP TYPE #{schema}.custom")
    {:ok, pid} = Reader.connect!(opts)
    Process.unlink(pid)

    try do
      {:ok, _} =
        Repo.transaction(fn ->
          query("UPDATE #{first} SET account_id=$1::text::uuid", [b])
          query("DELETE FROM #{second}")
          query("DELETE FROM #{first}")
        end)

      eventually(fn ->
        query("SELECT count(*) FROM cdc_changes WHERE stream=$1", [name]).rows == [[3]]
      end)

      hints =
        query(
          "SELECT account_id::text,fields FROM cdc_work WHERE stream=$1 AND ordinal=0 AND destination='live'",
          [name]
        ).rows

      assert Enum.sort(hints) == Enum.sort([[a, %{}], [b, %{}]])

      live = Keyword.put(opts, :destinations, live: Hint)
      assert :held = Dispatcher.once(Keyword.put(live, :tables, %{}))
      assert :complete = Dispatcher.once(live)
      assert :idle = Dispatcher.once(live)

      assert [[1, ^second, ^a, %{"status" => 1.25}], [2, ^first, ^b, %{"status" => 1.25}]] =
               query(
                 "SELECT ordinal,metadata->>'table',account_id::text,fields FROM cdc_work JOIN cdc_changes USING(stream,lsn,ordinal) WHERE stream=$1 AND destination != 'live' ORDER BY ordinal",
                 [name]
               ).rows
    after
      Supervisor.stop(pid)
    end
  end

  def observe_failure(_, measurements, metadata, parent) do
    send(parent, {:failure, measurements, metadata})
  end

  defp assert_safe_feedback do
    {:ok, state} = Server.init(app_name: GoodBase.CDC)

    assert state.ack_after_processing and state.durable_slot and
             state.slot_policy == :existing_only

    state = %{state | streaming?: true, in_txn: true, txn_lsn: 42, confirmed_lsn: 10}

    assert {:noreply, [<<?r, 10::64, 10::64, 10::64, _::binary>>], _} =
             Server.handle_data(<<?k, 100::64, 0::64, 1>>, state)

    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:walex, :replication, :processing_failed],
        &__MODULE__.observe_failure/4,
        self()
      )

    try do
      frame = <<?w, 0::64, 0::64, 0::64, ?R, 1::32, "SECRET_SENTINEL">>
      assert {:disconnect, {:decode_failed, _} = reason} = Server.handle_data(frame, state)
      assert_receive {:failure, _, metadata}
      refute inspect({reason, metadata}) =~ "SECRET_SENTINEL"
    after
      :telemetry.detach(handler)
    end
  end

  defp connection do
    db = Repo.config()[:database]

    [
      hostname: "localhost",
      port: Repo.config()[:port] || 5432,
      username: "cdc_reader",
      password: "unused",
      database: db,
      ssl: [verify: :verify_peer, cacertfile: System.fetch_env!("CDC_TEST_CA")]
    ]
  end
end
