defmodule GoodBase.Repo.Migrations.CompileInboundWebhookJobs do
  @moduledoc """
  Compiles `webhook_inbound_process` (`GoodBase.Webhooks.Inbound.ProcessJob`)
  into `pgflow.flows` and updates the daily `pgflow:webhook_jobs_prune` cron
  job (where `pg_cron` is installed) to prune it alongside the outbound jobs.
  """
  use Ecto.Migration

  @slug "webhook_inbound_process"
  @all_pruned "'webhook_deliver', 'webhook_sweep', 'webhook_retention', 'webhook_inbound_process'"
  @outbound_pruned "'webhook_deliver', 'webhook_sweep', 'webhook_retention'"

  def up do
    execute "SELECT pgflow.create_flow('#{@slug}', 3, 10, 120)"

    execute "SELECT pgflow.add_step('#{@slug}', '#{@slug}', ARRAY[]::text[], 3, 10, 120, NULL, 'single')"

    execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{@slug}'"

    execute """
    DO $do$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        PERFORM cron.unschedule(jobid) FROM cron.job
        WHERE jobname = 'pgflow:webhook_jobs_prune' AND username = CURRENT_USER;

        PERFORM cron.schedule('pgflow:webhook_jobs_prune', '49 3 * * *',
          $$SELECT pgflow.prune_data_older_than(make_interval(hours => 168), ARRAY[#{@all_pruned}])$$);
      END IF;
    END
    $do$
    """
  end

  def down do
    execute """
    DO $do$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        PERFORM cron.unschedule(jobid) FROM cron.job
        WHERE jobname = 'pgflow:webhook_jobs_prune' AND username = CURRENT_USER;

        PERFORM cron.schedule('pgflow:webhook_jobs_prune', '49 3 * * *',
          $$SELECT pgflow.prune_data_older_than(make_interval(hours => 168), ARRAY[#{@outbound_pruned}])$$);
      END IF;
    END
    $do$
    """

    execute "DELETE FROM pgflow.step_tasks WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.step_states WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.runs WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.deps WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.steps WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.flows WHERE flow_slug = '#{@slug}'"
    execute "SELECT pgmq.drop_queue('#{@slug}')"
  end
end
