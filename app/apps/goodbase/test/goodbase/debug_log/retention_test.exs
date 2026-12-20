defmodule GoodBase.DebugLog.RetentionTest do
  use GoodBase.DataCase, async: false

  import GoodBase.DebugLogFixtures

  alias GoodBase.DebugLog.{Entry, Retention}

  @now ~U[2026-12-07 12:00:00.000000Z]

  @doc false
  def forward(_event, measurements, _metadata, pid), do: send(pid, {:retention, measurements})

  defp watch do
    id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(id, [:goodbase, :debug_log, :retention], &__MODULE__.forward/4, self())

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp days_ago(days), do: DateTime.add(@now, -days, :day)

  test "entries older than the retention period are deleted and newer ones kept" do
    old = entry_fixture(occurred_at: days_ago(31))
    recent = entry_fixture(occurred_at: days_ago(29))

    assert Retention.run(now: @now) == %{deleted: 1}

    refute Repo.get(Entry, old.id)
    assert Repo.get(Entry, recent.id)
  end

  test "the retention period is the retention_days setting" do
    original = Application.get_env(:goodbase, GoodBase.DebugLog)
    on_exit(fn -> Application.put_env(:goodbase, GoodBase.DebugLog, original) end)
    Application.put_env(:goodbase, GoodBase.DebugLog, retention_days: 7)

    entry_fixture(occurred_at: days_ago(8))
    assert Retention.run(now: @now) == %{deleted: 1}
  end

  test "all expired entries are deleted across batches" do
    for _ <- 1..5, do: entry_fixture(occurred_at: days_ago(40))
    recent = entry_fixture(occurred_at: days_ago(1))

    assert Retention.run(now: @now, batch: 2) == %{deleted: 5}
    assert [%Entry{id: id}] = Repo.all(Entry)
    assert id == recent.id
  end

  test "a run reports how many entries it deleted" do
    watch()
    for _ <- 1..5, do: entry_fixture(occurred_at: days_ago(40))

    Retention.run(now: @now)
    assert_received {:retention, %{deleted: 5}}
  end

  test "a started Retention prunes on its own" do
    watch()
    old = entry_fixture(occurred_at: DateTime.add(DateTime.utc_now(), -40, :day))

    start_supervised!({Retention, interval_ms: 10})

    assert_receive {:retention, %{deleted: 1}}, 1_000
    refute Repo.get(Entry, old.id)
  end

  test "a started Retention does not run before its first interval" do
    watch()
    entry_fixture(occurred_at: DateTime.add(DateTime.utc_now(), -40, :day))

    start_supervised!({Retention, interval_ms: 60_000})

    refute_receive {:retention, _}, 50
    assert Repo.aggregate(Entry, :count) == 1
  end

  test "a supervisor listing the module starts it under the module's id" do
    assert %{id: Retention, start: {Retention, :start_link, [[]]}} = Retention.child_spec([])
  end
end
