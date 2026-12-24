defmodule GoodBase.PgFlow.SchedulesTest do
  use GoodBase.DataCase, async: false

  alias GoodBase.PgFlow.PruneJob
  alias GoodBase.TestEnv
  alias PgFlow.Cron.Backend

  test "every core job that declares a cron expression has a matching schedule" do
    {:ok, modules} = :application.get_key(:goodbase, :modules)

    declared =
      for module <- modules,
          Code.ensure_loaded?(module) and
            function_exported?(module, :__pgflow_cron_expression__, 0),
          cron = module.__pgflow_cron_expression__(),
          into: %{},
          do: {to_string(module.__pgflow_slug__()), cron}

    {:ok, backend} = Backend.probe(Repo)
    {:ok, crons} = PgFlow.Definitions.list_crons(Repo, backend: backend, limit: 500)

    scheduled =
      for cron <- crons, cron.is_active, into: %{}, do: {cron.flow_slug, cron.cron_expression}

    assert map_size(declared) > 1
    assert Map.take(scheduled, Map.keys(declared)) == declared
  end

  test "pruning deletes only old finished runs of listed queues" do
    TestEnv.put_env_on_exit(:goodbase, :extra_pgflow_prune,
      goodbase: ["notification_sweep"],
      removed: false
    )

    old = finished_run("notification_sweep", 8)
    recent = finished_run("notification_sweep", 6)
    unlisted = finished_run("spending_sweep", 8)

    assert PruneJob.run() == %{deleted_runs: 1}
    assert remaining([old, recent, unlisted]) == Enum.sort([recent, unlisted])
  end

  test "pruning with no listed queues deletes nothing" do
    TestEnv.put_env_on_exit(:goodbase, :extra_pgflow_prune, goodbase: false)
    old = finished_run("notification_sweep", 8)
    assert PruneJob.run() == %{deleted_runs: 0}
    assert remaining([old]) == [old]
  end

  defp finished_run(slug, days_ago) do
    [[id]] =
      Repo.query!("SELECT run_id::text FROM pgflow.start_flow($1, '{}'::jsonb)", [slug]).rows

    Repo.query!(
      "UPDATE pgflow.runs SET status='completed', remaining_steps=0, " <>
        "started_at=now()-make_interval(days => $2), completed_at=now()-make_interval(days => $2) " <>
        "WHERE run_id=$1::text::uuid",
      [id, days_ago]
    )

    id
  end

  defp remaining(ids) do
    Repo.query!("SELECT run_id::text FROM pgflow.runs WHERE run_id::text = ANY($1) ORDER BY 1", [
      ids
    ]).rows
    |> List.flatten()
  end
end
