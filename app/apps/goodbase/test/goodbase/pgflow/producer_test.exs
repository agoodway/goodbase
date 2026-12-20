defmodule GoodBase.PgFlow.ProducerTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.Postgres
  alias GoodBase.Audit.DeliverJob
  alias GoodBase.PgFlow.ProducerFlow
  alias GoodBase.Repo
  alias PgFlow.Worker.Bootstrap

  @setup_pgflow 20_261_201_125_755

  test "a fresh producer needs committed definitions but no local workers" do
    opts =
      Keyword.merge(Repo.config(),
        database: "goodbase_producer_#{System.pid()}_#{System.unique_integer([:positive])}",
        pool: DBConnection.ConnectionPool,
        pool_size: 2,
        log: false
      )

    :ok = Postgres.storage_up(opts)
    on_exit(fn -> :ok = Postgres.storage_down(opts) end)

    with_peer(opts, fn peer ->
      :peer.call(peer, Ecto.Migrator, :run, [Repo, :up, [to: @setup_pgflow, log: false]], 30_000)
      assert {:error, {:flow_not_compiled, "audit_deliver"}} = enqueue(peer)
      assert {:error, {:flow_not_compiled, "producer_echo"}} = start_flow(peer)

      for module <- [DeliverJob, ProducerFlow] do
        definition = :peer.call(peer, module, :__pgflow_definition__, [])

        assert {:ok, %{compilation_status: "compiled"}} =
                 :peer.call(peer, Bootstrap, :prepare, [Repo, definition])
      end
    end)

    with_peer(opts, fn peer ->
      config = [repo: Repo, jobs: [DeliverJob], signal_strategy: :notify]
      :ok = :peer.call(peer, Application, :put_env, [:goodbase, PgFlow, config])
      :ok = :peer.call(peer, Application, :delete_env, [:pgflow, :repo])

      :ok =
        :peer.call(peer, Application, :put_env, [
          :goodbase,
          :selected_workloads,
          MapSet.new([:web])
        ])

      assert [] = :peer.call(peer, GoodBase.PgFlow, :children, [])
      assert :disabled = :peer.call(peer, GoodBase.PgFlow, :start_worker, [DeliverJob])
      assert_producer_only(peer)
      assert {:ok, job_id} = enqueue(peer)
      assert {:ok, flow_id} = start_flow(peer)
      assert_producer_only(peer)

      sql = """
      SELECT run_id::text, flow_slug, r.input, r.status, t.status, t.attempts_count
      FROM pgflow.runs r JOIN pgflow.step_tasks t USING (run_id, flow_slug)
      ORDER BY flow_slug
      """

      assert [
               [^job_id, "audit_deliver", %{"entry" => 1}, "started", "queued", 0],
               [^flow_id, "producer_echo", %{"echo" => 2}, "started", "queued", 0]
             ] = :peer.call(peer, Repo, :query!, [sql]).rows

      assert :peer.call(peer, Repo, :query!, ["SELECT * FROM pgflow.workers"]).rows == []
    end)
  end

  defp enqueue(peer), do: :peer.call(peer, PgFlow, :enqueue, [DeliverJob, %{"entry" => 1}])
  defp start_flow(peer), do: :peer.call(peer, PgFlow, :start_flow, [ProducerFlow, %{"echo" => 2}])

  defp with_peer(opts, fun) do
    {:ok, peer, _} = :peer.start_link(%{connection: :standard_io, args: [~c"+S", ~c"2"]})

    try do
      boot_producer(peer, opts)
      fun.(peer)
    after
      :peer.stop(peer)
    end
  end

  defp boot_producer(peer, opts) do
    :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])

    for app <- [:elixir, :pgflow, :ecto_sql, :postgrex] do
      {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [app])
    end

    :peer.call(peer, Code, :require_file, ["producer_helper.exs", __DIR__])
    repo = Application.fetch_env!(:pgflow, :repo)
    :ok = :peer.call(peer, Application, :put_env, [:pgflow, :repo, repo])
    true = :peer.call(peer, ProducerFlow, :start_repo, [opts])
  end

  defp assert_producer_only(peer) do
    assert :peer.call(peer, :persistent_term, :get, [{PgFlow, :repo}, :absent]) == :absent
    refute :peer.call(peer, Process, :whereis, [PgFlow.Supervisor])
    refute :peer.call(peer, Process, :whereis, [PgFlow.WorkerSupervisor])
    refute :peer.call(peer, Process, :whereis, [PgFlow.Signal.Notify])
    refute :peer.call(peer, Process, :whereis, [PgFlow.Worker.StalledTaskRecovery])
  end
end
