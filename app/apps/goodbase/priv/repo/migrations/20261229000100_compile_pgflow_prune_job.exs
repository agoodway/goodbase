defmodule GoodBase.Repo.Migrations.CompilePgflowPruneJob do
  @moduledoc """
  Compiles `pgflow_prune` (`GoodBase.PgFlow.PruneJob`) into PgFlow and schedules
  it daily at 05:05.
  """
  use Ecto.Migration

  @slug "pgflow_prune"

  def up do
    execute "SELECT pgflow.create_flow('#{@slug}', 1, 1, 300)"

    execute "SELECT pgflow.add_step('#{@slug}', '#{@slug}', ARRAY[]::text[], 1, 1, 300, NULL, 'single')"

    execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{@slug}'"
    execute "SELECT pgflow.schedule_cron('#{@slug}', '5 5 * * *')"
  end

  def down do
    execute "SELECT pgflow.unschedule_cron('#{@slug}')"

    for table <- ~w(step_tasks step_states runs deps steps flows) do
      execute "DELETE FROM pgflow.#{table} WHERE flow_slug = '#{@slug}'"
    end

    execute "SELECT pgmq.drop_queue('#{@slug}')"
  end
end
