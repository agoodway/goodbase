defmodule GoodBase.Repo.Migrations.CompileAuditJobs do
  @moduledoc """
  Compiles `GoodBase.Audit.DeliverJob` into the database: its flow record in
  pgflow.flows (with flow_type = 'job'), its PGMQ queue and its step
  ('audit_deliver', 10 attempts).

  Run inputs hold audit entries, with IP addresses and user agents, so where
  pg_cron is installed a daily job prunes this job's run history older than
  seven days. Worktree and test databases have no pg_cron.
  """
  use Ecto.Migration

  @slug "audit_deliver"
  @attempts 10
  @delay 30
  @timeout 60
  @prune "pgflow:audit_jobs_prune"

  def up do
    execute "SELECT pgflow.create_flow('#{@slug}', #{@attempts}, #{@delay}, #{@timeout})"

    execute "SELECT pgflow.add_step('#{@slug}', '#{@slug}', ARRAY[]::text[], #{@attempts}, #{@delay}, #{@timeout}, NULL, 'single')"

    execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{@slug}'"

    execute """
    DO $do$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        PERFORM cron.schedule('#{@prune}', '52 3 * * *',
          $$SELECT pgflow.prune_data_older_than(make_interval(hours => 168), ARRAY['#{@slug}'])$$);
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
        WHERE jobname = '#{@prune}' AND username = CURRENT_USER;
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
