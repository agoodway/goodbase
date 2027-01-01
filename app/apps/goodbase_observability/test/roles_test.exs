defmodule GoodBase.Observability.RolesTest do
  # Applies the grants in ROLES.md to new roles, revokes PUBLIC's use of the
  # metrics database's public schema and runs a writer, a reporter and a cleanup
  # role. Roles are cluster-wide, so each has a random name and is dropped.
  use GoodBase.DataCase, async: false

  alias GoodBase.Accounts.{Scope, User}
  alias GoodBase.Observability.{Batch, MetricsDatabase, Retention, Storage}
  alias GoodBase.Observability.Repo, as: MetricsRepo

  @schema "goodbase_observability"
  @roles ~w(obs_report obs_write obs_cleanup)
  @lock "UPDATE (singleton) ON #{@schema}.storage_info"

  setup_all do
    MetricsDatabase.start!()
  end

  setup do
    MetricsDatabase.reset!()
    MetricsRepo.query!("REVOKE USAGE ON SCHEMA public FROM PUBLIC")
    on_exit(fn -> MetricsRepo.query!("GRANT USAGE ON SCHEMA public TO PUBLIC") end)

    suffix = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    roles = Map.new(@roles, &{&1, "#{&1}_#{suffix}"})

    for {_, role} <- roles do
      MetricsRepo.query!("CREATE ROLE #{role} NOLOGIN")

      on_exit(fn ->
        MetricsRepo.query!("DROP OWNED BY #{role}")
        MetricsRepo.query!("DROP ROLE #{role}")
      end)
    end

    for statement <- documented_grants(roles), do: MetricsRepo.query!(statement)

    [[minute]] =
      MetricsRepo.query!("SELECT date_trunc('minute', now()) - interval '5 minutes'").rows

    {:ok, target} = Storage.resolve()
    %{roles: roles, minute: minute, target: target}
  end

  test "ROLES.md grants let each role do its own work and the counters return to zero", ctx do
    user = Repo.insert!(%User{email: "roles@example.org", superadmin: true})
    batch = Batch.new(snapshot(ctx.minute), [{DateTime.add(ctx.minute, -60), ctx.minute}])

    as(ctx.roles["obs_write"], fn ->
      refute privilege?("has_table_privilege('#{@schema}.minutes', 'DELETE')")
      assert :ok = Batch.persist(batch)
      assert :ok = Batch.persist(batch)
    end)

    as(ctx.roles["obs_report"], fn ->
      refute privilege?("has_any_column_privilege('#{@schema}.storage_info', 'UPDATE')")
      assert Storage.status(ctx.target) == :ready

      assert {:ok, %{points: [%{heartbeats: 1}], retention: %{status: :unavailable}}} =
               GoodBase.Observability.summary(%Scope{user: user},
                 operation: {"members.invite", 1},
                 start: ctx.minute,
                 end: DateTime.add(ctx.minute, 60),
                 builds: ["roles"]
               )
    end)

    for {table, column} <- [minutes: :minute, collectors: :updated_at, receipts: :inserted_at] do
      assert %{num_rows: 1} =
               MetricsRepo.query!(
                 "UPDATE #{@schema}.#{table} SET #{column} = #{column} - interval '8 days'"
               )
    end

    assert %{num_rows: 1} =
             MetricsRepo.query!("""
             UPDATE #{@schema}.invalidations
             SET start_minute = start_minute - interval '8 days', end_minute = end_minute - interval '8 days'
             """)

    cleanup = ctx.roles["obs_cleanup"]
    # Without the fence lock, cleanup cannot hold the pin.
    MetricsRepo.query!("REVOKE #{@lock} FROM #{cleanup}")
    as(cleanup, fn -> assert {:error, :unavailable} = Retention.cleanup() end)
    MetricsRepo.query!("GRANT #{@lock} TO #{cleanup}")

    as(cleanup, fn ->
      refute privilege?("has_table_privilege('#{@schema}.minutes', 'INSERT')")
      assert {:ok, 4} = Retention.cleanup()

      assert %{status: :ok, minute_rows: 0, live_bytes: 0, last_cleanup_at: %DateTime{}} =
               Retention.health()
    end)

    for table <- ~w(minutes collectors invalidations receipts) do
      assert [[0]] = MetricsRepo.query!("SELECT count(*) FROM #{@schema}.#{table}").rows
    end
  end

  # Every SQL block in ROLES.md, for these roles.
  defp documented_grants(roles) do
    doc = File.read!(Path.expand("../ROLES.md", __DIR__))
    pattern = Regex.compile!(Enum.join(@roles, "|"))

    statements =
      for [_, block] <- Regex.scan(~r/```sql\n(.*?)```/s, doc),
          statement <- String.split(block, ";", trim: true),
          statement = String.trim(statement),
          statement != "",
          do: Regex.replace(pattern, statement, &roles[&1])

    assert length(statements) == 9
    statements
  end

  defp snapshot(minute) do
    %{
      minute: minute,
      collector_id: Ecto.UUID.generate(),
      build_id: "roles",
      operations: [{"members.invite", 1}],
      rows: [],
      coverage: :complete
    }
  end

  defp privilege?(check), do: MetricsRepo.query!("SELECT #{check}").rows == [[true]]

  # Report reads refuse a transaction, so SET ROLE holds for one checked-out connection.
  defp as(role, check) do
    MetricsRepo.checkout(fn ->
      MetricsRepo.query!("SET ROLE #{role}")

      try do
        assert [[^role, false, false]] =
                 MetricsRepo.query!("""
                 SELECT current_user, has_schema_privilege('public', 'USAGE'),
                        has_column_privilege('#{@schema}.storage_info', 'fenced', 'UPDATE')
                 """).rows

        check.()
      after
        MetricsRepo.query!("RESET ROLE")
      end
    end)
  end
end
