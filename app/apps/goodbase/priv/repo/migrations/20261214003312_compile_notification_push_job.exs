defmodule GoodBase.Repo.Migrations.CompileNotificationPushJob do
  use Ecto.Migration

  @slug "notification_push"
  @prune "pgflow:notification_push_prune"

  def up do
    execute "SELECT pgflow.create_flow('#{@slug}', 5, 30, 45)"

    execute "SELECT pgflow.add_step('#{@slug}', '#{@slug}', ARRAY[]::text[], 5, 30, 45, NULL, 'single')"

    execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{@slug}'"

    execute """
    DO $do$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        PERFORM cron.schedule('#{@prune}', '54 3 * * *',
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

    for table <- ~w(step_tasks step_states runs deps steps flows) do
      execute "DELETE FROM pgflow.#{table} WHERE flow_slug = '#{@slug}'"
    end

    execute "SELECT pgmq.drop_queue('#{@slug}')"
  end
end
