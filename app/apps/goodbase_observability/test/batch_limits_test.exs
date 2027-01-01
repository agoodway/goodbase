defmodule GoodBase.Observability.BatchLimitsTest do
  # Sets deployment labels in the OS environment. Tests start storage themselves.
  use ExUnit.Case, async: false

  alias GoodBase.Observability
  alias GoodBase.Observability.{Batch, MetricsDatabase, Repo, Storage}

  @limit 262_144
  @max 9_223_372_036_854_775_807
  @minute ~U[2026-12-21 12:00:00Z]
  @outcomes ~w(success accepted invalid rejected cancelled failed unknown exception)

  setup do
    refute Process.whereis(Storage)

    for key <- ~w(OBSERVABILITY_NODE_ID OBSERVABILITY_ROLLOUT_ID) do
      old = System.get_env(key)
      on_exit(fn -> if old, do: System.put_env(key, old), else: System.delete_env(key) end)
    end

    :ok
  end

  test "deployment labels are kept up to their byte limits and replaced past them" do
    for {key, field, limit} <- [
          {"OBSERVABILITY_NODE_ID", :node_id, 255},
          {"OBSERVABILITY_ROLLOUT_ID", :rollout_id, 128}
        ] do
      for {length, kept?} <- [{limit - 1, true}, {limit, true}, {limit + 1, false}] do
        label = String.duplicate("n", length)
        System.put_env(key, label)
        expected = if kept?, do: label, else: "unknown"
        assert Map.fetch!(Batch.new(%{}, []), field) == expected
      end
    end
  end

  test "32 operations with every name, label and counter at its limit fit one batch" do
    worst = worst_batch()
    assert byte_size(worst.node_id) == 255
    assert byte_size(worst.rollout_id) == 128
    assert length(worst.rows) == 256
    size = :erlang.external_size(worst)
    assert size > div(@limit, 2) and size <= @limit
  end

  test "a batch at the byte limit reaches storage and one byte over is refused before it" do
    worst = worst_batch()
    at_limit = pad(worst, @limit)
    over = pad(worst, @limit + 1)

    # Storage is stopped, so a batch that passes the size check is unavailable.
    assert Batch.persist(at_limit) == {:error, :unavailable}
    assert Batch.persist(over) == {:error, :conflict}
  end

  describe "against PostgreSQL" do
    setup do
      MetricsDatabase.start!()
      MetricsDatabase.reset!()
      System.put_env("OBSERVABILITY_NODE_ID", "n1")

      snapshot = %{
        minute: DateTime.add(MetricsDatabase.current_minute(), -12, :minute),
        collector_id: Ecto.UUID.generate(),
        build_id: "old",
        coverage: :complete,
        operations: [{"members.invite", 1}],
        rows: [row({"members.invite", 1}, "failed", 1, List.duplicate(0, 60) ++ [1])]
      }

      %{snapshot: snapshot}
    end

    test "a replay commits once, and changed, invalid or expired batches store nothing", ctx do
      batch = Batch.new(ctx.snapshot, [])
      assert :ok = Batch.persist(batch)
      assert :ok = Batch.persist(batch)
      stored = stored()
      assert stored == %{minute_rows: 2, minutes: 2, receipts: 1, collectors: 1, invalidations: 0}

      assert {:error, :conflict} = Batch.persist(%{batch | rows: []})
      [row] = ctx.snapshot.rows
      other = %{ctx.snapshot | collector_id: Ecto.UUID.generate(), rows: [%{row | count: -1}]}
      invalid = %{Batch.new(other, []) | node_id: "n2"}
      assert {:error, :conflict} = Batch.persist(invalid)
      expired = %{ctx.snapshot | minute: DateTime.add(ctx.snapshot.minute, -8, :day)}
      assert {:error, :expired} = Batch.persist(Batch.new(expired, []))
      assert stored() == stored
    end

    test "a second collector on the same node invalidates the minute for both builds", ctx do
      assert :ok = Batch.persist(Batch.new(ctx.snapshot, []))
      second = %{ctx.snapshot | collector_id: Ecto.UUID.generate(), build_id: "new"}
      duplicate = Batch.new(second, [])
      assert {:error, :duplicate_collector} = Batch.persist(duplicate)
      assert {:error, :duplicate_collector} = Batch.persist(duplicate)

      assert [["new", minute], ["old", minute]] =
               query!("""
               SELECT build_id, start_minute FROM goodbase_observability.invalidations
               JOIN goodbase_observability.collectors USING (epoch, collector_id) ORDER BY 1
               """)

      assert DateTime.compare(minute, ctx.snapshot.minute) == :eq
      assert %{minutes: 2, receipts: 1} = stored()
    end

    test "a full store records the losses and takes the batch once there is room", ctx do
      config = Application.fetch_env!(:goodbase_observability, Observability)
      on_exit(fn -> Application.put_env(:goodbase_observability, Observability, config) end)
      full = Keyword.put(config, :max_rows, 1)
      Application.put_env(:goodbase_observability, Observability, full)
      gap = {DateTime.add(ctx.snapshot.minute, -60), ctx.snapshot.minute}
      batch = Batch.new(ctx.snapshot, [gap])
      assert {:error, :capacity} = Batch.persist(batch)
      assert {:error, :capacity} = Batch.persist(batch)
      assert %{minute_rows: 0, minutes: 0, receipts: 0, invalidations: 1} = stored()

      Application.put_env(:goodbase_observability, Observability, config)
      assert :ok = Batch.persist(batch)
      assert %{minute_rows: 2, minutes: 2, receipts: 1, invalidations: 1} = stored()
    end

    test "the largest batch 32 operations can make is stored whole", ctx do
      worst = %{worst_batch() | minute: ctx.snapshot.minute}
      assert :ok = Batch.persist(worst)
      assert :ok = Batch.persist(worst)
      assert %{minute_rows: 288, minutes: 288, receipts: 1, invalidations: 32} = stored()

      assert [[256]] =
               query!(
                 "SELECT count(*) FROM goodbase_observability.minutes WHERE count = #{@max} AND sum_us = #{@max}"
               )
    end
  end

  defp stored do
    [[minute_rows]] = query!("SELECT minute_rows FROM goodbase_observability.capacity")

    for table <- ~w(minutes receipts collectors invalidations)a,
        into: %{minute_rows: minute_rows} do
      [[count]] = query!("SELECT count(*) FROM goodbase_observability.#{table}")
      {table, count}
    end
  end

  defp query!(sql), do: Repo.query!(sql).rows

  defp worst_batch do
    System.put_env("OBSERVABILITY_NODE_ID", String.duplicate("n", 255))
    System.put_env("OBSERVABILITY_ROLLOUT_ID", String.duplicate("r", 128))
    bin = div(@max, 61)

    operations =
      for i <- 1..32, do: {String.pad_trailing("operation#{i}.", 80, "x"), 2_147_483_647}

    rows =
      for {name, revision} <- operations, outcome <- @outcomes do
        row({name, revision}, outcome, @max, List.duplicate(bin, 61))
      end

    gaps =
      for i <- 1..32, do: {DateTime.add(@minute, -120 * i), DateTime.add(@minute, 60 - 120 * i)}

    snapshot = %{
      minute: @minute,
      collector_id: Ecto.UUID.generate(),
      build_id: String.duplicate("b", 128),
      coverage: :partial,
      operations: operations,
      rows: rows
    }

    Batch.new(snapshot, gaps)
  end

  defp row({name, revision}, outcome, count, bins) do
    %{
      metric: "operation",
      subject: name,
      revision: revision,
      layout: 1,
      outcome: outcome,
      count: count,
      timed_count: Enum.sum(bins),
      sum_us: count,
      bins: bins
    }
  end

  defp pad(batch, size) do
    empty = :erlang.external_size(Map.put(batch, :padding, ""))
    padded = Map.put(batch, :padding, String.duplicate("p", size - empty))
    assert :erlang.external_size(padded) == size
    padded
  end
end
