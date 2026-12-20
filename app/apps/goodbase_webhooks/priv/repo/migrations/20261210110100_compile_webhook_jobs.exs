defmodule GoodBase.Repo.Migrations.CompileWebhookJobs do
  @moduledoc """
  Compiles the webhook job definitions into the database: for each, its flow
  record in pgflow.flows (with flow_type = 'job'), its PGMQ queue and its
  step.

    * 'webhook_deliver' (`GoodBase.Webhooks.DeliverJob`), 3 attempts, which
      cover crashes only: delivery outcomes schedule their own retries;
    * 'webhook_sweep' (`GoodBase.Webhooks.SweepJob`), every minute;
    * 'webhook_retention' (`GoodBase.Webhooks.RetentionJob`), daily.

  The cron schedules, and a daily prune of these jobs' run history older
  than seven days, are installed only where pg_cron is, as for the
  notification jobs.
  """
  use Ecto.Migration

  @jobs [
    {"webhook_deliver", 3, 10, 120},
    {"webhook_sweep", 1, 1, 120},
    {"webhook_retention", 1, 1, 300}
  ]

  @schedules [
    {"pgflow:webhook_sweep", "* * * * *", "webhook_sweep"},
    {"pgflow:webhook_retention", "45 3 * * *", "webhook_retention"}
  ]

  def up do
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
        PERFORM cron.schedule('pgflow:webhook_jobs_prune', '49 3 * * *',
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
      |> Kernel.++(["pgflow:webhook_jobs_prune"])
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
  end
end
