defmodule GoodBase.Repo.Migrations.CompileDataMigrationJobs do
  use Ecto.Migration

  @jobs [
    {"data_migration", 1, 1, 120}
  ]

  @schedules [
    {"data_migration", "* * * * *"}
  ]

  def up do
    alter table(:data_migration_runs) do
      add :dispatch_revision, :bigint
      add :dispatch_until, :timestamptz
      add :dispatch_job, :uuid
    end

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
    alter table(:data_migration_runs) do
      remove :dispatch_revision
      remove :dispatch_until
      remove :dispatch_job
    end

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
