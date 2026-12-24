defmodule GoodBase.Repo.Migrations.CompileNotificationPushJob do
  use Ecto.Migration

  @slug "notification_push"

  def up do
    execute "SELECT pgflow.create_flow('#{@slug}', 5, 30, 45)"

    execute "SELECT pgflow.add_step('#{@slug}', '#{@slug}', ARRAY[]::text[], 5, 30, 45, NULL, 'single')"

    execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{@slug}'"
  end

  def down do
    for table <- ~w(step_tasks step_states runs deps steps flows) do
      execute "DELETE FROM pgflow.#{table} WHERE flow_slug = '#{@slug}'"
    end

    execute "SELECT pgmq.drop_queue('#{@slug}')"
  end
end
