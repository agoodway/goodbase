defmodule GoodBase.Observability.RetentionTest do
  use ExUnit.Case, async: false

  alias GoodBase.Observability
  alias GoodBase.Observability.{Capacity, MetricsDatabase, Repo, Retention}

  # One minute row and its receipt are charged 2,048 + 512 live bytes. Physical
  # storage is charged 2,048 per row. Both budgets add a 16 MiB floor and leave 5%
  # free for diagnostics. Writers keep a 19,456-byte live and 256 KiB physical margin.
  @floor 16 * 1_024 * 1_024
  @support 19_456
  @page_margin 262_144

  setup_all do
    MetricsDatabase.start!()
  end

  setup do
    config = Application.fetch_env!(:goodbase_observability, Observability)
    on_exit(fn -> Application.put_env(:goodbase_observability, Observability, config) end)
    %{configure: &Application.put_env(:goodbase_observability, Observability, config ++ &1)}
  end

  test "byte limits follow max_rows, rounded up so a full row limit fits below 95%", ctx do
    assert %{max_rows: 5_000_000, max_bytes: 13_491_344_438, max_physical_bytes: 10_796_607_596} =
             Retention.health()

    ctx.configure.(max_rows: 1_000_000)

    assert %{max_bytes: 2_712_397_070, max_physical_bytes: 2_173_449_702} = Retention.health()

    for rows <- [999_999, 1_000_000, 1_000_001] do
      ctx.configure.(max_rows: rows)
      health = Retention.health()
      assert smallest_budget?(health.max_bytes, rows * 2_560 + @floor)
      assert smallest_budget?(health.max_physical_bytes, rows * 2_048 + @floor)
    end

    ctx.configure.(max_rows: 1_000_000, max_bytes: 7, max_physical_bytes: 9)
    assert %{max_bytes: 7, max_physical_bytes: 9, pressure: true} = Retention.health()
  end

  test "admission stops at the row limit and leaves the final rows for diagnostics", ctx do
    used = usage().minute_rows
    ctx.configure.(max_rows: used + 2)

    assert {:error, :rollback} =
             rolled_back(fn minute ->
               # One below the limit, then exactly at it, then one above.
               assert :ok = Capacity.reserve(Repo, minute, 1)
               assert :ok = Capacity.reserve(Repo, minute, 1)
               assert usage().minute_rows == used + 2
               assert {:error, :capacity} = Capacity.reserve(Repo, minute, 1)
               assert :ok = Capacity.reserve(Repo, minute, 0)
               assert usage().minute_rows == used + 2
             end)

    assert usage().minute_rows == used
  end

  test "admission refuses one byte past either byte limit", ctx do
    for {count, percent} <- [{0, 100}, {1, 95}] do
      %{live_bytes: live, physical_bytes: physical} = usage()
      live_limit = limit(live + count * 2_048 + @support, percent)
      physical_limit = limit(physical + count * 2_048 + @page_margin, percent)

      for {opts, expected} <- [
            {[max_bytes: live_limit, max_physical_bytes: physical_limit], :ok},
            {[max_bytes: live_limit - 1, max_physical_bytes: physical_limit],
             {:error, :capacity}},
            {[max_bytes: live_limit, max_physical_bytes: physical_limit - 1], {:error, :capacity}}
          ] do
        ctx.configure.(opts)

        assert {:error, :rollback} =
                 rolled_back(fn minute ->
                   assert Capacity.reserve(Repo, minute, count) == expected
                 end)
      end
    end
  end

  test "admission takes only closed minutes, except a shutdown's partial one" do
    assert {:error, :rollback} =
             rolled_back(fn minute ->
               current = DateTime.add(minute, 1, :minute)
               future = DateTime.add(minute, 2, :minute)
               assert {:error, :clock_skew} = Capacity.reserve(Repo, current, 1)
               assert :ok = Capacity.reserve(Repo, current, 1, :shutdown)
               assert :ok = Capacity.reserve(Repo, current, 0)
               assert {:error, :clock_skew} = Capacity.reserve(Repo, future, 0)
               assert {:error, :clock_skew} = Capacity.reserve(Repo, future, 1, :shutdown)
               expired = DateTime.add(minute, -8, :day)
               assert {:error, :expired} = Capacity.reserve(Repo, expired, 1)
             end)
  end

  test "a clock that moved stops admission and cleanup" do
    on_exit(fn -> :persistent_term.erase({Capacity, :clock_offset}) end)
    MetricsDatabase.reset!()
    assert {:ok, 0} = Retention.cleanup()

    skewed = fn ->
      assert %{status: :clock_skew} = Retention.health()
      assert {:error, :clock_skew} = Retention.cleanup()

      assert {:error, :rollback} =
               rolled_back(&assert {:error, :clock_skew} = Capacity.reserve(Repo, &1, 1))
    end

    cleaned_at("now() + interval '1 hour'")
    skewed.()
    cleaned_at("now()")
    assert %{status: :ok} = Retention.health()

    offset = :persistent_term.get({Capacity, :clock_offset})
    :persistent_term.put({Capacity, :clock_offset}, offset - 60_000)
    skewed.()
  end

  test "cleanup deletes 1,000 expired rows at a time and keeps gaps still in the window" do
    MetricsDatabase.reset!()

    # 1,001 expired minutes, one retained minute, and a collector whose only
    # evidence is a gap that ends inside the window.
    Repo.query!("""
    INSERT INTO goodbase_observability.collectors
      (epoch, collector_id, node_id, boot_id, build_id, rollout_id, updated_at)
    SELECT epoch, gen_random_uuid(), name, gen_random_uuid(), 'b1', 'test', now() - interval '192 hours'
    FROM goodbase_observability.storage_info, unnest(ARRAY['expired', 'gap', 'retained']) name
    """)

    Repo.query!("""
    INSERT INTO goodbase_observability.minutes
      (epoch, minute, collector_id, metric, subject, outcome, revision)
    SELECT epoch, date_trunc('minute', now(), 'UTC') - n * interval '1 minute',
           collector_id, 'operation', 'members.invite', 'success', 1
    FROM goodbase_observability.collectors
    JOIN (SELECT 'retained' AS node_id, 1 AS n
          UNION ALL SELECT 'expired', generate_series(11000, 12000)) x USING (node_id)
    """)

    Repo.query!("""
    INSERT INTO goodbase_observability.invalidations (epoch, collector_id, start_minute, end_minute)
    SELECT epoch, collector_id, date_trunc('minute', now()) - interval '200 hours',
           date_trunc('minute', now()) -
             CASE node_id WHEN 'gap' THEN interval '1 hour' ELSE interval '190 hours' END
    FROM goodbase_observability.collectors WHERE node_id <> 'retained'
    """)

    Repo.query!("""
    INSERT INTO goodbase_observability.receipts (epoch, batch_id, digest, inserted_at)
    SELECT epoch, gen_random_uuid(), sha256('old'), now() - interval '192 hours'
    FROM goodbase_observability.storage_info
    """)

    Repo.query!("UPDATE goodbase_observability.capacity SET minute_rows = 1002")

    assert {:ok, 1_000} = Retention.cleanup()
    assert %{status: :behind, minute_rows: 2} = Retention.health()
    # The last expired minute, then its gap, the receipt and its collector.
    assert {:ok, 4} = Retention.cleanup()
    assert %{status: :ok, minute_rows: 1} = Retention.health()
    assert {:ok, 0} = Retention.cleanup()

    assert [["gap"], ["retained"]] =
             Repo.query!("SELECT node_id FROM goodbase_observability.collectors ORDER BY 1").rows

    assert [[1]] = Repo.query!("SELECT count(*) FROM goodbase_observability.invalidations").rows
    MetricsDatabase.reset!()
  end

  defp cleaned_at(sql),
    do: Repo.query!("UPDATE goodbase_observability.capacity SET last_cleanup_at = #{sql}")

  # The smallest budget whose 95% still covers `bytes`.
  defp smallest_budget?(budget, bytes),
    do: budget * 95 >= bytes * 100 and (budget - 1) * 95 < bytes * 100

  # The smallest limit that admits `needed` bytes when writers may use `percent` of it.
  defp limit(needed, percent), do: div(needed * 100 + percent - 1, percent)

  defp usage, do: Repo.transact(fn -> {:ok, Capacity.usage(Repo)} end) |> elem(1)

  defp rolled_back(fun) do
    Repo.transact(fn ->
      [[minute]] =
        Repo.query!("SELECT date_trunc('minute', now(), 'UTC') - interval '1 minute'").rows

      fun.(minute)
      {:error, :rollback}
    end)
  end
end
