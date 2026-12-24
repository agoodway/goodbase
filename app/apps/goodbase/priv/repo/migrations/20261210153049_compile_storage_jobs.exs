defmodule GoodBase.Repo.Migrations.CompileStorageJobs do
  @moduledoc """
  Compiles the storage maintenance jobs into PgFlow:

    * `storage_cleanup_pending` (`GoodBase.Storage.CleanupPendingJob`), hourly;
    * `storage_purge_deleted` (`GoodBase.Storage.PurgeDeletedJob`), daily at 03:30.
  """
  use Ecto.Migration

  @jobs [
    {"storage_cleanup_pending", 1, 1, 300},
    {"storage_purge_deleted", 1, 1, 300}
  ]

  @schedules [
    {"storage_cleanup_pending", "20 * * * *"},
    {"storage_purge_deleted", "30 3 * * *"}
  ]

  def up do
    for {slug, attempts, delay, timeout} <- @jobs do
      execute "SELECT pgflow.create_flow('#{slug}', #{attempts}, #{delay}, #{timeout})"

      execute "SELECT pgflow.add_step('#{slug}', '#{slug}', ARRAY[]::text[], #{attempts}, #{delay}, #{timeout}, NULL, 'single')"

      execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{slug}'"
    end

    for {slug, cron} <- @schedules do
      execute "SELECT pgflow.schedule_cron('#{slug}', '#{cron}')"
    end
  end

  def down do
    for {slug, _cron} <- @schedules do
      execute "SELECT pgflow.unschedule_cron('#{slug}')"
    end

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
