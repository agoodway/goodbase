defmodule GoodBase.Hooks.ClusterTest do
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Hooks
  alias GoodBase.Hooks.{DeliverJob, DeliveryAdapter, Live, Runtime}
  alias GoodBase.HooksFixtures
  alias GoodBase.HooksFixtures.{CommerceSource, Domain, Peer}
  alias GoodBase.Repo

  @key "commerce.order.completed"
  @moduletag skip:
               if(System.get_env("MIX_TEST_PARTITION") != "_hooks_peer",
                 do: "requires disposable distributed worker database",
                 else: false
               )

  @tag timeout: 150_000
  test "a committed occurrence reaches both nodes and only its failing target retries" do
    assert Node.alive?()
    assert String.ends_with?(Repo.config()[:database], "_hooks_peer")
    Sandbox.mode(Repo, :auto)
    previous = Hooks.runtime()

    on_exit(fn ->
      :persistent_term.put(Hooks, previous)
      Sandbox.mode(Repo, :manual)
    end)

    assert [[0]] =
             Repo.query!("select count(*) from pgflow.runs where flow_slug='hooks_deliver'").rows

    Process.register(self(), Peer)
    Enum.each(Live.children(), &start_supervised!/1)
    ctx = HooksFixtures.account(GoodBase.AccountsFixtures.account_fixture().id)

    handlers =
      for id <- ~w(once retry exhaust reject timeout),
          do: %{Domain.handler(:emit, id) | key: @key, mode: :durable, callback: Peer}

    Process.put(:handlers, handlers)

    rt =
      Runtime.build!(
        sources: [CommerceSource],
        providers: [Domain],
        delivery: {DeliveryAdapter, [authorize: &Peer.allow/3]}
      )

    :persistent_term.put(Hooks, rt)
    {:ok, ref} = Live.subscribe(ctx.scope, @key)
    {:ok, peer, remote} = :peer.start_link(%{name: :peer.random_name(), args: [~c"+S", ~c"2"]})

    try do
      :ok = :erpc.call(remote, :code, :add_paths, [:code.get_path()])
      {:ok, _} = :erpc.call(remote, :application, :ensure_all_started, [:elixir])
      Node.spawn(remote, Peer, :observe, [self(), rt, ctx.scope, @key])
      assert_receive :ready, 10_000
      {:ok, {_, group, _}} = Registry.meta(GoodBase.PubSub, :pubsub)
      eventually(fn -> length(:pg.get_members(Phoenix.PubSub, group)) == 2 end)

      assert {:ok, :done} =
               Repo.transact(fn ->
                 :ok = Hooks.emit(ctx, @key, %{"order_id" => "one", "total_cents" => 900})

                 assert [[0]] =
                          Task.async(fn ->
                            Repo.query!(
                              "select count(*) from pgflow.runs where flow_slug='hooks_deliver'"
                            ).rows
                          end)
                          |> Task.await()

                 {:ok, :done}
               end)

      assert_receive {:goodbase_signal, ^ref, %{id: id}, _}, 2000
      assert_receive {:remote, ^id}, 2000

      start_supervised!(
        {PgFlow,
         repo: Repo,
         cron_backend: :disabled,
         jobs: [DeliverJob],
         min_poll_interval: 50,
         max_poll_interval: 100}
      )

      assert_receive {"once", 1, _}, 10_000
      assert_receive {"retry", 1, key}, 10_000
      release_retry("retry", 1)
      assert_receive {"retry", 2, ^key}, 10_000
      release_retry("retry", 2)
      assert_receive {"retry", 3, ^key}, 10_000

      assert_receive {"reject", 1, _}, 10_000
      assert_receive {:waiting, pid}, 10_000
      monitor = Process.monitor(pid)

      for attempt <- 1..7 do
        assert_receive {"exhaust", ^attempt, _}, 10_000
        release_retry("exhaust", attempt)
      end

      assert_receive {"exhaust", 8, _}, 10_000
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 70_000
      release_retry("timeout", 1)
      assert_receive {"timeout", 2, _}, 10_000

      eventually(fn ->
        Repo.query!("""
        SELECT r.input->'target'->>'handler_id', r.status, t.attempts_count,
               r.output->'hooks_deliver'->>'outcome', r.output->'hooks_deliver'->>'reason'
        FROM pgflow.runs r JOIN pgflow.step_tasks t USING (run_id)
        WHERE r.flow_slug='hooks_deliver' ORDER BY 1
        """).rows == [
          ["exhaust", "failed", 8, nil, nil],
          ["once", "completed", 1, "ok", nil],
          ["reject", "completed", 1, "rejected", "forbidden"],
          ["retry", "completed", 3, "ok", nil],
          ["timeout", "completed", 2, "ok", nil]
        ]
      end)

      refute_received {"once", _, _}
      refute_received {:remote, _}
      refute_received {:goodbase_signal, _, _, _}
    after
      :peer.stop(peer)
    end
  end

  defp release_retry(id, attempt) do
    eventually(fn ->
      Repo.query!(
        """
        SELECT pgmq.set_vt(queue_name, message_id, 0)
        FROM pgflow.step_tasks t JOIN pgflow.runs r USING (run_id)
        WHERE t.flow_slug='hooks_deliver' AND t.status='queued' AND attempts_count=$1
        AND r.input->'target'->>'handler_id'=$2
        """,
        [attempt, id]
      ).num_rows == 1
    end)
  end

  defp eventually(fun, tries \\ 100)
  defp eventually(fun, 0), do: assert(fun.())

  defp eventually(fun, n) do
    unless fun.() do
      receive do
      after
        50 -> eventually(fun, n - 1)
      end
    end
  end
end
