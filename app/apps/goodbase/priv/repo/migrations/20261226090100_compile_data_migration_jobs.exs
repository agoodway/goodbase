defmodule GoodBase.Repo.Migrations.CompileDataMigrationJobs do
  use Ecto.Migration

  @jobs [
    {"data_migration", 1, 1, 120}
  ]

  @schedules [
    {"pgflow:data_migration", "* * * * *", "data_migration"}
  ]

  @prune "pgflow:data_migration_prune"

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

    schedules =
      Enum.map_join(@schedules, "\n", fn {name, cron, slug} ->
        "    PERFORM cron.schedule('#{name}', '#{cron}', " <>
          "$$SELECT pgflow.start_flow('#{slug}', '{}'::jsonb)$$);"
      end)

    pruned = Enum.map_join(@jobs, ", ", &"'#{elem(&1, 0)}'")

    execute """
    DO $do$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    #{schedules}
        PERFORM cron.schedule('#{@prune}', '25 4 * * *',
          $$SELECT pgflow.prune_data_older_than(make_interval(hours => 168), ARRAY[#{pruned}])$$);
      END IF;
    END
    $do$
    """
  end

  def down do
    alter table(:data_migration_runs) do
      remove :dispatch_revision
      remove :dispatch_until
      remove :dispatch_job
    end

    names =
      @schedules
      |> Enum.map(&elem(&1, 0))
      |> Kernel.++([@prune])
      |> Enum.map_join(", ", &"'#{&1}'")

    execute """
    DO $do$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
        PERFORM cron.unschedule(jobid) FROM cron.job
        WHERE jobname IN (#{names}) AND username = CURRENT_USER;
      END IF;
    END
    $do$
    """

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
