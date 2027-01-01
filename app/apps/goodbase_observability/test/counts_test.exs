defmodule GoodBase.Observability.CountsTest do
  use ExUnit.Case, async: false

  alias GoodBase.Features
  alias GoodBase.Observability.{Counts, MetricsDatabase, Repo, Storage}

  @invite {"members.invite", 1}
  @checkout {"orders.checkout", 2}
  @old_checkout {"orders.checkout", 1}

  setup_all do
    Features.publish!(
      sources: [{"goodbase_web", GoodBaseWeb.Features.Members}, {"test", MetricsDatabase.Orders}],
      strict: true,
      counts: Counts
    )

    on_exit(fn -> Features.publish!() end)
    MetricsDatabase.start!()
  end

  setup %{epoch: epoch} do
    MetricsDatabase.reset!()
    old = MetricsDatabase.collector(epoch, "old", "n1")
    new = MetricsDatabase.collector(epoch, "new", "n2")
    t0 = DateTime.add(MetricsDatabase.current_minute(), -20, :minute)
    %{old: old, new: new, t0: t0, at: &DateTime.add(t0, &1, :minute)}
  end

  test "Observability is the registered counts provider" do
    assert Application.get_env(:goodbase, GoodBase.Features)[:counts] == Counts
  end

  # m0: both observed, invitations have calls, checkout is idle.
  # m1: the old build observes invitations only, so checkout is not recorded.
  # m2: no collector wrote anything.
  # m3: a rolling deploy: only the new build observes checkout.
  # m4: the new build's minute is partial and sees every other outcome.
  defp history(%{epoch: e, old: old, new: new, at: at}) do
    MetricsDatabase.minute(e, old, at.(0), [@invite, @checkout, @old_checkout], [
      {@invite, :success, 18, 10},
      {@invite, :rejected, 1, 10},
      {@old_checkout, :success, 100, 10}
    ])

    MetricsDatabase.minute(e, old, at.(1), [@invite])
    MetricsDatabase.minute(e, old, at.(3), [@invite])
    MetricsDatabase.minute(e, new, at.(3), [@invite, @checkout], [{@checkout, :failed, 2, 60}])

    MetricsDatabase.minute(
      e,
      new,
      at.(4),
      [@invite, @checkout],
      for(o <- ~w(accepted invalid cancelled unknown exception)a, do: {@invite, o, 1, 40}),
      partial: true
    )
  end

  test "idle, unrecorded and missing-collector minutes differ, per minute", ctx do
    history(ctx)
    window = %{from: ctx.t0, to: ctx.at.(5), bucket_seconds: 60}
    assert {:ok, result} = Counts.counts([@invite, @checkout], window)
    assert Map.keys(result) |> Enum.sort() == [@invite, @checkout]

    checkout = result[@checkout]
    assert checkout.minutes == %{recorded: 3, not_recorded: 1, no_collector: 1}

    assert checkout.buckets == [
             %{at: ctx.at.(0), build_id: "old", coverage: :complete, outcomes: %{}},
             %{at: ctx.at.(3), build_id: "new", coverage: :complete, outcomes: %{failed: 2}},
             %{at: ctx.at.(4), build_id: "new", coverage: :partial, outcomes: %{}}
           ]

    # The revision 1 calls never reach revision 2, and its only timed calls overflow.
    assert checkout.p95_us == :overflow

    invite = result[@invite]
    assert invite.minutes == %{recorded: 4, not_recorded: 0, no_collector: 1}

    assert invite.buckets == [
             %{
               at: ctx.at.(0),
               build_id: "old",
               coverage: :complete,
               outcomes: %{success: 18, rejected: 1}
             },
             %{at: ctx.at.(1), build_id: "old", coverage: :complete, outcomes: %{}},
             %{at: ctx.at.(3), build_id: "new", coverage: :complete, outcomes: %{}},
             %{at: ctx.at.(3), build_id: "old", coverage: :complete, outcomes: %{}},
             %{
               at: ctx.at.(4),
               build_id: "new",
               coverage: :partial,
               outcomes: %{accepted: 1, invalid: 1, cancelled: 1, unknown: 1, exception: 1}
             }
           ]

    # 24 timed calls: rank 23 falls in bin 40, whose upper bound is 1 s.
    assert invite.p95_us == 1_000_000
  end

  test "a longer bucket is partial when any of its minutes is missing", ctx do
    history(ctx)
    window = %{from: ctx.t0, to: ctx.at.(5), bucket_seconds: 300}
    assert {:ok, %{@checkout => checkout}} = Counts.counts([@checkout], window)

    assert checkout.buckets == [
             %{at: ctx.t0, build_id: "new", coverage: :partial, outcomes: %{failed: 2}},
             %{at: ctx.t0, build_id: "old", coverage: :partial, outcomes: %{}}
           ]

    MetricsDatabase.reset!()
    old = MetricsDatabase.collector(ctx.epoch, "old", "n1")
    for i <- 0..4, do: MetricsDatabase.minute(ctx.epoch, old, ctx.at.(i), [@checkout])
    assert {:ok, %{@checkout => checkout}} = Counts.counts([@checkout], window)
    assert [%{coverage: :complete, outcomes: %{}}] = checkout.buckets
    assert checkout.p95_us == nil
  end

  test "lost minutes and duplicate collectors weaken coverage", ctx do
    %{epoch: e, old: old, at: at} = ctx
    MetricsDatabase.minute(e, old, at.(0), [@checkout])
    MetricsDatabase.minute(e, old, at.(1), [@checkout])

    Repo.insert_all(
      "invalidations",
      [%{epoch: e, collector_id: old, start_minute: at.(1), end_minute: at.(2), reason: "loss"}],
      prefix: "goodbase_observability"
    )

    twin = MetricsDatabase.collector(e, "old", "n1")
    MetricsDatabase.minute(e, twin, at.(0), [@checkout])
    window = %{from: ctx.t0, to: at.(2), bucket_seconds: 60}
    assert {:ok, %{@checkout => %{buckets: buckets}}} = Counts.counts([@checkout], window)
    assert Enum.map(buckets, & &1.coverage) == [:unknown, :partial]
  end

  test "only minutes retention keeps and the writer has flushed are counted", ctx do
    %{epoch: e, old: old} = ctx
    now = MetricsDatabase.current_minute()

    MetricsDatabase.minute(e, old, DateTime.add(now, -8, :day), [@checkout], [
      {@checkout, :failed, 5, 10}
    ])

    MetricsDatabase.minute(e, old, DateTime.add(now, -2, :minute), [@checkout])
    MetricsDatabase.minute(e, old, DateTime.add(now, -1, :minute), [@checkout])

    window = %{from: DateTime.add(now, -9, :day), to: DateTime.utc_now(), bucket_seconds: 60}
    {result, changed?} = at_stable_minute(fn -> Counts.counts([@checkout], window) end)

    unless changed? do
      assert {:ok, %{@checkout => checkout}} = result
      # The kept window ends at the newest flushed minute, two minutes before now.
      assert checkout.minutes == %{recorded: 1, not_recorded: 0, no_collector: 168 * 60 - 2}
      assert [%{at: at, outcomes: %{}}] = checkout.buckets
      assert at == DateTime.add(now, -2, :minute)
    end
  end

  test "a window that ends now stops before the minute that just closed", ctx do
    %{epoch: e, old: old} = ctx
    now = MetricsDatabase.current_minute()

    for i <- 1..10,
        do: MetricsDatabase.minute(e, old, DateTime.add(now, -i, :minute), [@checkout])

    window = %{from: DateTime.add(now, -10, :minute), to: DateTime.utc_now(), bucket_seconds: 60}
    {result, changed?} = at_stable_minute(fn -> Counts.counts([@checkout], window) end)

    unless changed? do
      assert {:ok, %{@checkout => %{minutes: minutes, buckets: buckets}}} = result
      assert minutes == %{recorded: 9, not_recorded: 0, no_collector: 0}
      assert length(buckets) == 9
    end
  end

  test "no observed operation means every minute reads as no collector", ctx do
    window = %{from: ctx.t0, to: ctx.at.(3), bucket_seconds: 60}
    assert {:ok, result} = Counts.counts([@invite, @checkout], window)

    for key <- [@invite, @checkout] do
      assert result[key] == %{
               buckets: [],
               p95_us: nil,
               minutes: %{recorded: 0, not_recorded: 0, no_collector: 3},
               answers: %{recorded: false, complete: false, comparable: false}
             }
    end
  end

  test "32 operations are read at once", ctx do
    keys = for i <- 1..32, do: {"op.n#{i}", 1}

    for i <- 0..59,
        do:
          MetricsDatabase.minute(ctx.epoch, ctx.old, DateTime.add(ctx.t0, i - 45, :minute), keys)

    window = %{from: DateTime.add(ctx.t0, -45, :minute), to: ctx.at.(15), bucket_seconds: 60}
    assert {:ok, result} = Counts.counts(keys, window)
    assert map_size(result) == 32
    assert Enum.all?(result, fn {_, op} -> op.minutes.recorded == 60 end)
  end

  test "waits up to 2 seconds for the report lock, then is unavailable", ctx do
    window = %{from: ctx.t0, to: ctx.at.(1), bucket_seconds: 60}
    holder = hold_report_lock()
    {elapsed, result} = :timer.tc(fn -> Counts.counts([@checkout], window) end, :millisecond)
    assert result == {:error, :unavailable}
    assert elapsed in 1_900..4_000
    release(holder)

    holder = hold_report_lock()
    Process.send_after(holder.pid, :release, 300)
    {elapsed, result} = :timer.tc(fn -> Counts.counts([@checkout], window) end, :millisecond)
    assert {:ok, %{@checkout => _}} = result
    assert elapsed >= 250
    assert {:ok, :released} = Task.await(holder)
  end

  defp hold_report_lock do
    owner = self()

    holder =
      Task.async(fn ->
        Repo.transact(fn ->
          Repo.query!(
            "SELECT pg_advisory_xact_lock(hashtextextended('goodbase_observability:report', 0))"
          )

          send(owner, :held)
          receive do: (:release -> {:ok, :released})
        end)
      end)

    assert_receive :held, 5_000
    holder
  end

  defp release(holder) do
    send(holder.pid, :release)
    assert {:ok, :released} = Task.await(holder)
  end

  test "invalid requests, stopped storage and a missing target are errors, never raised", ctx do
    window = %{from: ctx.t0, to: ctx.at.(1), bucket_seconds: 60}

    for {keys, window} <- [
          {[{"x", 0}], window},
          {[{:x, 1}], window},
          {:all, window},
          {[@checkout], %{window | bucket_seconds: 90}},
          {[@checkout], %{window | from: ~N[2026-01-01 00:00:00]}},
          {[@checkout], %{from: ctx.t0}}
        ] do
      assert Counts.counts(keys, window) == {:error, :unavailable}
    end

    assert Counts.counts([], window) == {:ok, %{}}

    config = Application.fetch_env!(:goodbase_observability, GoodBase.Observability)

    Application.put_env(
      :goodbase_observability,
      GoodBase.Observability,
      Keyword.delete(config, :epoch)
    )

    try do
      assert Counts.counts([@checkout], window) == {:error, :not_configured}
    after
      Application.put_env(:goodbase_observability, GoodBase.Observability, config)
    end

    # The suite runs with collection off, so a configured target reads either way.
    refute config[:enabled]
    assert {:ok, _} = Counts.counts([@checkout], window)
    :ok = Supervisor.terminate_child(GoodBase.Observability, Storage)

    try do
      assert Counts.counts([@checkout], window) == {:error, :unavailable}
    after
      {:ok, _} = Supervisor.restart_child(GoodBase.Observability, Storage)
      %{status: :ready} = Storage.health()
    end
  end

  # Reruns once when the database's minute ticks during the call.
  defp at_stable_minute(fun) do
    before = MetricsDatabase.current_minute()
    result = fun.()

    if MetricsDatabase.current_minute() == before do
      {result, false}
    else
      before = MetricsDatabase.current_minute()
      result = fun.()
      {result, MetricsDatabase.current_minute() != before}
    end
  end
end
