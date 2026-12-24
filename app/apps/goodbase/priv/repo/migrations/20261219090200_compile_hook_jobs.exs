defmodule GoodBase.Repo.Migrations.CompileHookJobs do
  @moduledoc """
  Compiles `GoodBase.Hooks.DeliverJob` into the database: its flow record in
  pgflow.flows (with flow_type = 'job'), its PGMQ queue and its step
  ('hooks_deliver', 8 attempts).

  Run inputs hold event projections, so `GoodBase.PgFlow.PruneJob` deletes this
  job's finished runs after seven days.
  """
  use Ecto.Migration

  @slug "hooks_deliver"
  @attempts 8
  @delay 30
  @timeout 60
  def up do
    execute "SELECT pgflow.create_flow('#{@slug}', #{@attempts}, #{@delay}, #{@timeout})"

    execute "SELECT pgflow.add_step('#{@slug}', '#{@slug}', ARRAY[]::text[], #{@attempts}, #{@delay}, #{@timeout}, NULL, 'single')"

    execute "UPDATE pgflow.flows SET flow_type = 'job' WHERE flow_slug = '#{@slug}'"
  end

  def down do
    execute "SELECT flow_slug FROM pgflow.flows WHERE flow_slug = '#{@slug}' FOR UPDATE"

    execute """
    DO $do$ BEGIN
      IF EXISTS (SELECT FROM pgflow.runs WHERE flow_slug = '#{@slug}' AND status NOT IN ('completed', 'failed')) THEN
        RAISE EXCEPTION 'Drain hooks_deliver before rollback';
      END IF;
    END $do$
    """

    execute "DELETE FROM pgflow.step_tasks WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.step_states WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.runs WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.deps WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.steps WHERE flow_slug = '#{@slug}'"
    execute "DELETE FROM pgflow.flows WHERE flow_slug = '#{@slug}'"
    execute "SELECT pgmq.drop_queue('#{@slug}')"
  end
end
