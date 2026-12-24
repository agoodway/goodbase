defmodule GoodBase.Repo.Migrations.CompileNotificationJobs do
  @moduledoc """
  Compiles the notification job definitions into the database: for each, its
  flow record in pgflow.flows (with flow_type = 'job'), its PGMQ queue and
  its step.

    * 'notification_deliver' (`GoodBase.Notifications.DeliverJob`), 5 attempts;
    * 'notification_sweep' (`GoodBase.Notifications.SweepJob`), every minute;
    * 'notification_retention' (`GoodBase.Notifications.RetentionJob`), daily.
  """
  use Ecto.Migration

  @jobs [
    {"notification_deliver", 5, 30, 120},
    {"notification_sweep", 1, 1, 120},
    {"notification_retention", 1, 1, 300}
  ]

  @schedules [
    {"notification_sweep", "* * * * *"},
    {"notification_retention", "15 3 * * *"}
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
