defmodule GoodBase.DebugLog.Retention do
  @moduledoc """
  Deletes debug log entries older than the `:retention_days` setting.

  A GenServer runs the prune once an hour on an in-process timer, so it
  works on every host with no pg_cron or job queue. Two nodes pruning at the
  same time is harmless. Each run emits `[:goodbase, :debug_log, :retention]`
  with the measurement `%{deleted: n}`.

  `run/1` is public for pruning by hand from a console.
  """
  import Ecto.Query

  alias GoodBase.DebugLog.{Entry, Settings}
  alias GoodBase.IntervalWorker
  alias GoodBase.Repo

  @default_batch 1000

  @doc """
  Starts the hourly prune.

  ## Options

    * `:interval_ms` - time between runs (default one hour). The first run is
      one interval after start, and each interval gets up to 10% added at
      random so nodes started together drift apart.
    * `:name` - the registered name (default `GoodBase.DebugLog.Retention`)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    IntervalWorker.start_link(
      [
        name: Keyword.get(opts, :name, __MODULE__),
        run: &run/0,
        label: "Debug log retention"
      ] ++ Keyword.take(opts, [:interval_ms])
    )
  end

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Deletes every entry whose `occurred_at` is older than the retention period.

  ## Options

    * `:now` - the `DateTime` to count the period back from (default now)
    * `:batch` - how many entries one delete statement removes (default 1000)
  """
  @spec run(keyword()) :: %{deleted: non_neg_integer()}
  def run(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    batch = Keyword.get(opts, :batch, @default_batch)
    cutoff = DateTime.add(now, -Settings.get(:retention_days), :day)

    deleted = delete_batches(cutoff, batch, 0)
    :telemetry.execute([:goodbase, :debug_log, :retention], %{deleted: deleted}, %{})
    %{deleted: deleted}
  end

  defp delete_batches(cutoff, batch, total) do
    expired = from(e in Entry, where: e.occurred_at < ^cutoff, select: e.id, limit: ^batch)

    {count, _rows} =
      Repo.delete_all(from(e in Entry, where: e.id in subquery(expired)), log: false)

    if count < batch, do: total + count, else: delete_batches(cutoff, batch, total + count)
  end
end
