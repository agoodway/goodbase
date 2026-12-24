defmodule GoodBase.Repo.Migrations.CompileSupportReminderJobs do
  @moduledoc """
  Compiles `GoodBase.Support.Reminders.SweepJob` and
  `GoodBase.Support.Reminders.DeliverJob` into `pgflow.flows` and their PGMQ
  queues, and schedules the sweep every minute.
  """
  use Ecto.Migration

  @jobs [
    {"support_reminder_sweep", 1, 30, 120},
    {"support_reminder_deliver", 3, 30, 60}
  ]

  def up do
    for {slug, attempts, delay, timeout} <- @jobs do
      execute "SELECT pgflow.create_flow('#{slug}', #{attempts}, #{delay}, #{timeout})"

      execute "SELECT pgflow.add_step('#{slug}', '#{slug}', ARRAY[]::text[], #{attempts}, #{delay}, #{timeout}, NULL, 'single')"

      execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{slug}'"
    end

    execute "SELECT pgflow.schedule_cron('support_reminder_sweep', '* * * * *')"
  end

  def down do
    execute "SELECT pgflow.unschedule_cron('support_reminder_sweep')"

    for {slug, _attempts, _delay, _timeout} <- @jobs do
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
