defmodule GoodBase.Repo.Migrations.CompileSetupRecheckJob do
  use Ecto.Migration

  @slug "setup_recheck"
  @schedule "pgflow:setup_recheck"
  @prune "pgflow:setup_recheck_prune"

  def up do
    execute "SELECT pgflow.create_flow('#{@slug}', 1, 1, 120)"

    execute "SELECT pgflow.add_step('#{@slug}', '#{@slug}', ARRAY[]::text[], 1, 1, 120, NULL, 'single')"

    execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{@slug}'"

    execute """
    DO $do$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        PERFORM cron.schedule('#{@schedule}', '* * * * *',
          $$SELECT pgflow.start_flow('#{@slug}', '{}'::jsonb)$$);
        PERFORM cron.schedule('#{@prune}', '35 4 * * *',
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
        WHERE jobname IN ('#{@schedule}', '#{@prune}') AND username = CURRENT_USER;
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
