defmodule GoodBase.Repo.Migrations.CompileWebhookJobs do
  @moduledoc """
  Compiles the webhook job definitions into the database: for each, its flow
  record in pgflow.flows (with flow_type = 'job'), its PGMQ queue and its
  step.

    * 'webhook_deliver' (`GoodBase.Webhooks.DeliverJob`), 3 attempts, which
      cover crashes only: delivery outcomes schedule their own retries;
    * 'webhook_sweep' (`GoodBase.Webhooks.SweepJob`), every minute;
    * 'webhook_retention' (`GoodBase.Webhooks.RetentionJob`), daily.
  """
  use Ecto.Migration

  @jobs [
    {"webhook_deliver", 3, 10, 120},
    {"webhook_sweep", 1, 1, 120},
    {"webhook_retention", 1, 1, 300}
  ]

  @schedules [
    {"webhook_sweep", "* * * * *"},
    {"webhook_retention", "45 3 * * *"}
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
