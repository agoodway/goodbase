defmodule GoodBase.Repo.Migrations.CompileInboundWebhookJobs do
  @moduledoc """
  Compiles `webhook_inbound_process` (`GoodBase.Webhooks.Inbound.ProcessJob`)
  into `pgflow.flows`.
  """
  use Ecto.Migration

  @slug "webhook_inbound_process"

  def up do
    execute "SELECT pgflow.create_flow('#{@slug}', 3, 10, 120)"

    execute "SELECT pgflow.add_step('#{@slug}', '#{@slug}', ARRAY[]::text[], 3, 10, 120, NULL, 'single')"

    execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{@slug}'"

  end

  def down do
    execute "DELETE FROM pgflow.step_tasks WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.step_states WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.runs WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.deps WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.steps WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.flows WHERE flow_slug = '#{@slug}'"
    execute "SELECT pgmq.drop_queue('#{@slug}')"
  end
end
