defmodule GoodBase.Repo.Migrations.CompileSpendingJobs do
  use Ecto.Migration

  @jobs [
    {"spending_sweep", 1, 1, 120},
    {"spending_reconcile", 1, 1, 120},
    {"spending_alerts", 1, 1, 120}
  ]

  @schedules [
    {"pgflow:spending_sweep", "* * * * *", "spending_sweep"},
    {"pgflow:spending_reconcile", "* * * * *", "spending_reconcile"},
    {"pgflow:spending_alerts", "* * * * *", "spending_alerts"}
  ]

  @prune "pgflow:spending_jobs_prune"

  def up do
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
