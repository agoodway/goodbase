defmodule GoodBase.Issues.Retention do
  @moduledoc """
  Prunes local error occurrences and orphaned errors older than the configured
  `:retention_days` setting.

  Runs hourly on an in-process timer with jitter, matching
  `GoodBase.DebugLog.Retention`. `run/1` is public for console runs and tests.
  """
  use GenServer

  import Ecto.Query

  require Logger

  alias GoodBase.Issues.{CloudForwarder, Config, Error, Occurrence}
  alias GoodBase.Repo

  @default_interval_ms :timer.hours(1)
  @default_batch 1_000

  @doc "Starts the hourly retention GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Deletes occurrences older than `retention_days`, then deletes errors whose
  `last_occurrence_at` is older than `retention_days` and that have no
  remaining occurrences.
  """
  @spec run(keyword()) :: %{
          deleted_occurrences: non_neg_integer(),
          deleted_errors: non_neg_integer()
        }
  def run(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    batch = Keyword.get(opts, :batch, @default_batch)
    days = Keyword.get_lazy(opts, :retention_days, &Config.retention_days/0)
    cutoff = DateTime.add(now, -days, :day)

    deleted_occurrences = delete_expired_occurrences(cutoff, batch, 0)
    deleted_errors = delete_orphaned_errors(cutoff, batch, 0)

    if deleted_errors > 0 do
      _ = CloudForwarder.reload_muted()
    end

    :telemetry.execute(
      [:goodbase_issues, :retention],
      %{deleted_occurrences: deleted_occurrences, deleted_errors: deleted_errors},
      %{}
    )

    %{deleted_occurrences: deleted_occurrences, deleted_errors: deleted_errors}
  end

  defp delete_expired_occurrences(cutoff, batch, total) do
    expired =
      from(o in Occurrence, where: o.inserted_at < ^cutoff, select: o.id, limit: ^batch)

    {count, _rows} =
      Repo.delete_all(from(o in Occurrence, where: o.id in subquery(expired)), log: false)

    if count < batch,
      do: total + count,
      else: delete_expired_occurrences(cutoff, batch, total + count)
  end

  defp delete_orphaned_errors(cutoff, batch, total) do
    orphaned =
      from(e in Error,
        left_join: o in Occurrence,
        on: o.error_id == e.id,
        where: e.last_occurrence_at < ^cutoff and is_nil(o.id),
        select: e.id,
        limit: ^batch
      )

    {count, _rows} =
      Repo.delete_all(from(e in Error, where: e.id in subquery(orphaned)), log: false)

    if count < batch,
      do: total + count,
      else: delete_orphaned_errors(cutoff, batch, total + count)
  end

  @impl true
  def init(opts) do
    interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)
    schedule(interval_ms)
    {:ok, %{interval_ms: interval_ms}}
  end

  @impl true
  def handle_info(:run, state) do
    run_safely()
    schedule(state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp run_safely do
    run()
  rescue
    _error -> Logger.error("GoodBase.Issues retention run failed")
  catch
    _kind, _reason -> Logger.error("GoodBase.Issues retention run failed")
  end

  defp schedule(interval_ms) do
    jitter = :rand.uniform(max(div(interval_ms, 10), 1)) - 1
    Process.send_after(self(), :run, interval_ms + jitter)
  end
end
