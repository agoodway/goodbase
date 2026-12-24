defmodule GoodBase.Repo.Migrations.CompileSetupRecheckJob do
  use Ecto.Migration

  @slug "setup_recheck"

  def up do
    execute "SELECT pgflow.create_flow('#{@slug}', 1, 1, 120)"

    execute "SELECT pgflow.add_step('#{@slug}', '#{@slug}', ARRAY[]::text[], 1, 1, 120, NULL, 'single')"

    execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{@slug}'"

    execute "SELECT pgflow.schedule_cron('#{@slug}', '* * * * *')"
  end

  def down do
    execute "SELECT pgflow.unschedule_cron('#{@slug}')"

    execute "DELETE FROM pgflow.step_tasks WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.step_states WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.runs WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.deps WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.steps WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.flows WHERE flow_slug = '#{@slug}'"
    execute "SELECT pgmq.drop_queue('#{@slug}')"
  end
end
