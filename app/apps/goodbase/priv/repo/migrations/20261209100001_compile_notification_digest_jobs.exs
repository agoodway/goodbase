defmodule GoodBase.Repo.Migrations.CompileNotificationDigestJobs do
  @moduledoc """
  Compiles the digest job definitions into the database, as
  `CompileNotificationJobs` does for the other notification jobs:

    * 'notification_digest_dispatch' (`GoodBase.Notifications.DigestJob`),
      every minute;
    * 'notification_digest_send' (`GoodBase.Notifications.SendDigestJob`),
      3 attempts.

  The cron schedule, and a daily prune of these jobs' run history older than
  seven days, are installed only where pg_cron is.
  """
  use Ecto.Migration

  @jobs [
    {"notification_digest_dispatch", 1, 1, 120},
    {"notification_digest_send", 3, 60, 120}
  ]

  @schedules [
    {"pgflow:notification_digest_dispatch", "* * * * *", "notification_digest_dispatch"}
  ]

  @prune "pgflow:notification_digest_jobs_prune"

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
        PERFORM cron.schedule('#{@prune}', '52 3 * * *',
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
  end
end
