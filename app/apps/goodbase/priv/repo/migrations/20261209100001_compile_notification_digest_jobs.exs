defmodule GoodBase.Repo.Migrations.CompileNotificationDigestJobs do
  @moduledoc """
  Compiles the digest job definitions into the database, as
  `CompileNotificationJobs` does for the other notification jobs:

    * 'notification_digest_dispatch' (`GoodBase.Notifications.DigestJob`),
      every minute;
    * 'notification_digest_send' (`GoodBase.Notifications.SendDigestJob`),
      3 attempts.
  """
  use Ecto.Migration

  @jobs [
    {"notification_digest_dispatch", 1, 1, 120},
    {"notification_digest_send", 3, 60, 120}
  ]

  @schedules [
    {"notification_digest_dispatch", "* * * * *"}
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
