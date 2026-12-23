defmodule GoodBase.Repo.Migrations.AddPaymentsUsageReportsAndJobs do
  use Ecto.Migration

  @jobs [
    {"payments_seat_sync", 5, 2, 60},
    {"payments_usage_report", 3, 1, 600}
  ]

  @schedules [
    {"pgflow:payments_usage_report", "0 * * * *", "payments_usage_report"}
  ]

  @prune "pgflow:payments_wave2_jobs_prune"

  def up do
    create table(:payments_usage_reports, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :account_id, references(:accounts, type: :binary_id, on_delete: :delete_all), null: false
      add :usage_key, :string, null: false
      add :period, :utc_datetime_usec, null: false
      add :reported_units, :bigint, null: false, default: 0
      add :last_identifier, :string
      add :pending_delta, :bigint
      add :pending_identifier, :string
      add :pending_timestamp, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:payments_usage_reports, [:account_id, :usage_key, :period],
             name: :payments_usage_reports_account_key_period_index
           )

    for {slug, attempts, delay, timeout} <- @jobs do
      execute "SELECT pgflow.create_flow('#{slug}', #{attempts}, #{delay}, #{timeout})"

      execute "SELECT pgflow.add_step('#{slug}', '#{slug}', ARRAY[]::text[], #{attempts}, #{delay}, #{timeout}, NULL, 'single')"

      execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{slug}'"
    end

    schedules =
      Enum.map_join(@schedules, "\n", fn {name, cron, slug} ->
        "    PERFORM cron.schedule('#{name}', '#{cron}', " <>
          "$$SELECT pgflow.start_flow('#{slug}', '{}'::jsonb)$$);"
      end)

    pruned = Enum.map_join(@jobs, ", ", &"'#{elem(&1, 0)}'")

    execute """
    DO $do$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    #{schedules}
        PERFORM cron.schedule('#{@prune}', '45 4 * * *',
          $$SELECT pgflow.prune_data_older_than(make_interval(hours => 168), ARRAY[#{pruned}])$$);
      END IF;
    END
    $do$
    """
  end

  def down do
    names =
      @schedules
      |> Enum.map(&elem(&1, 0))
      |> Kernel.++([@prune])
      |> Enum.map_join(", ", &"'#{&1}'")

    execute """
    DO $do$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        PERFORM cron.unschedule(jobid) FROM cron.job
        WHERE jobname IN (#{names}) AND username = CURRENT_USER;
      END IF;
    END
    $do$
    """

    for {slug, _attempts, _delay, _timeout} <- Enum.reverse(@jobs) do
      execute "DELETE FROM pgflow.step_tasks WHERE flow_slug = '#{slug}'"
      execute "DELETE FROM pgflow.step_states WHERE flow_slug = '#{slug}'"
      execute "DELETE FROM pgflow.runs WHERE flow_slug = '#{slug}'"
      execute "DELETE FROM pgflow.deps WHERE flow_slug = '#{slug}'"
      execute "DELETE FROM pgflow.steps WHERE flow_slug = '#{slug}'"
      execute "DELETE FROM pgflow.flows WHERE flow_slug = '#{slug}'"
      execute "SELECT pgmq.drop_queue('#{slug}')"
    end

    drop table(:payments_usage_reports)
  end
end
