defmodule GoodBase.DataMigration.Dispatcher do
  @moduledoc """
  Schedules committed batches. Queue reservations are independent of execution
  leases. A changed revision is immediately eligible, a lost delivery becomes
  eligible again two minutes after its intended delivery time.

  Configure :interval_ms (default 60_000) and :delay_seconds between successful
  batches (default 0) under config :goodbase, GoodBase.DataMigration.Dispatcher.
  """
  use GenServer
  alias GoodBase.DataMigration.{Job, Notifications, PluginSource}
  alias GoodBase.Plugins.Deployment
  alias GoodBase.Repo

  @doc "Add after PgFlow. The database is available only at child startup."
  @spec children() :: [module()]
  def children, do: if(consumer?(), do: [__MODULE__], else: [])

  @doc "Whether the local node consumes core PgFlow jobs."
  @spec consumer?() :: boolean()
  def consumer?, do: GoodBase.PgFlow.consumer?({:goodbase, :pgflow})

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(_) do
    if consumer?() do
      interval = config(:interval_ms, 60_000)
      true = is_integer(interval) and interval > 0
      {:ok, interval, {:continue, :check_timer}}
    else
      :ignore
    end
  end

  @impl true
  def handle_continue(:check_timer, interval) do
    if timer_needed?(), do: Process.send_after(self(), :sweep, interval)
    {:noreply, interval}
  end

  @doc "Check for the active sweep schedule, including installations without pg_cron."
  @spec timer_needed?() :: boolean()
  def timer_needed? do
    case Repo.query("SELECT EXISTS (SELECT FROM pg_extension WHERE extname='pg_cron')") do
      {:ok, %{rows: [[false]]}} ->
        true

      {:ok, %{rows: [[true]]}} ->
        case Repo.query(
               "SELECT EXISTS (SELECT FROM cron.job WHERE jobname='pgflow:data_migration' AND username=current_user AND active)"
             ) do
          {:ok, %{rows: [[true]]}} -> false
          _ -> true
        end

      _ ->
        true
    end
  rescue
    DBConnection.ConnectionError -> true
    Postgrex.Error -> true
  end

  @impl true
  def handle_info(:sweep, interval) do
    try do
      sweep()
    rescue
      DBConnection.ConnectionError -> :ok
      Postgrex.Error -> :ok
    end

    Process.send_after(self(), :sweep, interval)
    {:noreply, interval}
  end

  defp config(key, default),
    do: Keyword.get(Application.get_env(:goodbase, __MODULE__, []), key, default)

  @doc "Consumer recovery pass. Disabled workloads leave runs pending."
  @spec sweep() :: :disabled | {:ok, non_neg_integer()} | {:error, term()}
  def sweep do
    if consumer?() do
      Notifications.sweep()
      enqueue_pending()
    else
      :disabled
    end
  end

  @doc "Producer entry point for release eval, including nodes without local workers."
  @spec enqueue_pending() :: {:ok, non_neg_integer()} | {:error, term()}
  def enqueue_pending, do: dispatch(nil)

  @doc "Queue the next batch from the committed ledger state."
  @spec reschedule(binary()) :: {:ok, non_neg_integer()} | {:error, term()}
  def reschedule(id), do: dispatch(Ecto.UUID.dump!(id))

  defp dispatch(id) do
    delay = config(:delay_seconds, 0)
    plan = PluginSource.build!(Deployment.catalog!())

    automatic =
      for d <- plan.definitions,
          d.trigger == :automatic and d.phase == :background,
          do: d.checksum

    manual =
      for d <- plan.definitions, d.trigger == :manual or d.phase == :cleanup, do: d.checksum

    Repo.transact(fn ->
      rows =
        Repo.query!(
          """
          SELECT r.id, GREATEST(0, ceil(extract(epoch FROM
            (CASE WHEN r.status='pending' AND r.cursor IS NOT NULL
              THEN r.updated_at + make_interval(secs => $2::int)
              ELSE r.next_retry_at END) - clock_timestamp()))::int)
          FROM data_migration_runs r
          JOIN data_migration_definitions d ON d.id=r.definition_id
          JOIN data_migration_deployments i ON i.id=r.deployment_id
          WHERE ($1::uuid IS NULL OR r.id=$1)
            AND i.plan_digest=$3
            AND NOT EXISTS (SELECT FROM data_migration_deployments n
                            WHERE n.environment=i.environment AND n.generation>i.generation)
            AND (d.checksum=ANY($4::text[]) OR (d.checksum=ANY($5::text[]) AND EXISTS (
              SELECT FROM data_migration_approvals a WHERE a.run_id=r.id
                AND a.revoked_at IS NULL AND a.expires_at>clock_timestamp())))
            AND (r.status IN ('pending','retry') OR
                 (r.status='running' AND r.lease_expires_at<=clock_timestamp()))
            AND (r.dispatch_revision IS DISTINCT FROM r.revision OR r.dispatch_until<=clock_timestamp())
          ORDER BY r.dispatch_until NULLS FIRST, r.id
          LIMIT 100 FOR UPDATE OF r SKIP LOCKED
          """,
          [id, delay, plan.digest, automatic, manual]
        ).rows

      Enum.each(rows, &enqueue/1)
      {:ok, length(rows)}
    end)
  end

  defp enqueue([id, seconds]) do
    input = %{"run_id" => Ecto.UUID.load!(id)}

    case PgFlow.enqueue(Job, input, delay_seconds: seconds) do
      {:ok, job} ->
        Repo.query!(
          """
          UPDATE data_migration_runs SET dispatch_revision=revision, dispatch_job=$2,
            dispatch_until=clock_timestamp()+make_interval(secs => $3::int+120)
          WHERE id=$1
          """,
          [id, Ecto.UUID.dump!(job), seconds]
        )

      {:error, _} ->
        Repo.rollback(:enqueue_failed)
    end
  end

  @doc "Consume the current reservation once, even across concurrent deliveries."
  @spec take_delivery(binary(), binary()) :: boolean()
  def take_delivery(id, job) do
    Repo.query!(
      "UPDATE data_migration_runs SET dispatch_job=NULL WHERE id=$1 AND dispatch_job=$2 AND dispatch_revision=revision",
      [Ecto.UUID.dump!(id), Ecto.UUID.dump!(job)]
    ).num_rows == 1
  end
end
