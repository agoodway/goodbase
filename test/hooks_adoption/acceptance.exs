import ExUnit.Assertions
alias GoodBase.{Accounts, AccountsFixtures, AuthorizationFixtures, Hooks, Plugins, Repo}
alias GoodBase.Hooks.{Context, DeliverJob, DeliveryAdapter, Live}
alias GoodBase.Plugins.{Activation, Reconciler}

defmodule Acceptance do
  @behaviour Hooks.Provider
  @behaviour Hooks.Observer
  import ExUnit.Assertions
  @event "commerce.order.completed"
  def handlers do
    [
      %Hooks.Handler{
        key: @event,
        kind: :emit,
        id: "healthy",
        version: 1,
        mode: :durable,
        callback: __MODULE__
      }
    ]
  end

  def handle(event, _) do
    send(Shop.Adapter, {:healthy, event.id})
    :ok
  end

  def allow(scope, @event, nil),
    do:
      match?(
        {:ok, _},
        GoodBase.Authorization.load_scope(Accounts.Scope.for_user(scope.user), scope.account)
      )

  def fence(%{data: %{"order_id" => id}} = event, %{handler_id: "award"} = target, deliver) do
    execution = DeliverJob.execution()
    send(Shop.Adapter, {:attempt, id, execution})
    fault = :persistent_term.get({__MODULE__, id}, nil)

    case {fault, execution.attempt} do
      {:exhaust, _} ->
        {:error, :unavailable}

      {:retry, 1} ->
        {:error, :unavailable}

      {:interrupt, 1} ->
        :ok = Activation.with_local_effect(event, target, deliver)
        exit(:before_ack)

      _ ->
        Activation.with_local_effect(event, target, deliver)
    end
  end

  def fence(e, t, d), do: Activation.with_local_effect(e, t, d)

  def enable(scope, id, caps, rev \\ 0) do
    attrs = %{
      contract_id: Plugins.catalog().by_id[id].contract_id,
      settings_version: 1,
      capabilities: caps,
      settings: %{},
      secret_refs: %{}
    }

    {:ok, row} = Activation.enable(scope, id, attrs, rev)
    row
  end

  def settings(scope, attrs, expected) do
    ctx = Context.account!(scope)

    {:ok, ^expected} =
      Repo.transact(fn ->
        {:ok, defaults} =
          Hooks.filter(ctx, "accounts.settings.defaults", %{"time_zone" => "Etc/UTC"})

        {:ok, saved} = Accounts.update_account_settings(scope, Map.merge(defaults, attrs))
        :ok = Hooks.emit(ctx, "accounts.settings.updated", %{"time_zone" => saved.time_zone})
        {:ok, saved.time_zone}
      end)

    assert Repo.get!(Accounts.Account, scope.account.id).time_zone == expected
  end

  def order(scope, %{"subtotal_cents" => n} = input, id) when map_size(input) == 1 do
    ctx = Context.account!(scope)

    Repo.transact(fn ->
      {:ok, %{"total_cents" => total}} =
        Hooks.filter(ctx, "commerce.cart.total", Map.put(input, "total_cents", n))

      if is_integer(total) and total >= 0 do
        Repo.query!("INSERT INTO orders VALUES ($1,$2,$3)", [id, ctx.account_id, total])
        :ok = Hooks.emit(ctx, @event, %{"order_id" => id, "total_cents" => total})
        {:ok, total}
      else
        {:error, :invalid}
      end
    end)
  end

  def order(_, _, _), do: {:error, :invalid}
  def saved(id), do: Repo.query!("SELECT account_id,total FROM orders WHERE id=$1", [id]).rows

  def points(id),
    do:
      Repo.query!(
        "SELECT account_id::text,event_id,points FROM acme_loyalty.awards WHERE order_id=$1",
        [id]
      ).rows

  def buy(scope, total, fault \\ nil, n \\ 1000) do
    id = Ecto.UUID.generate()
    :persistent_term.put({__MODULE__, id}, fault)
    {:ok, ^total} = order(scope, %{"subtotal_cents" => n}, id)
    assert saved(id) == [[scope.account.id, total]]
    id
  end

  def jobs(id) do
    Repo.query!(
      """
      SELECT r.input->'target'->>'handler_id',r.status,t.attempts_count,
      r.output->'hooks_deliver'->>'outcome',r.output->'hooks_deliver'->>'reason',
      r.input->'event'->>'id',r.input->'target'->>'generation',r.run_id::text,r.input->'context'->>'account_id'
      FROM pgflow.runs r JOIN pgflow.step_tasks t USING(run_id)
      WHERE r.flow_slug='hooks_deliver' AND
      coalesce(r.input->'event'->'data'->>'order_id',r.input->'event'->'data'->>'account_user_id')=$1 ORDER BY 1
      """,
      [id],
      log: false
    ).rows
  end

  def eventually(fun, n \\ 200)
  def eventually(fun, 0), do: assert(fun.())

  def eventually(fun, n) do
    unless fun.() do
      Process.sleep(50)
      eventually(fun, n - 1)
    end
  end

  def release(id, attempt) do
    eventually(fn ->
      Repo.query!(
        """
        SELECT pgmq.set_vt(queue_name,message_id,0)
        FROM pgflow.step_tasks t JOIN pgflow.runs r USING(run_id)
        WHERE t.flow_slug='hooks_deliver' AND t.status='queued' AND attempts_count=$1
        AND r.input->'target'->>'handler_id'='award' AND r.input->'event'->'data'->>'order_id'=$2
        """,
        [attempt, id],
        log: false
      ).num_rows == 1
    end)
  end

  def finish(id, account, count, outcome \\ "ok", points \\ 9) do
    status = if outcome == "failed", do: "failed", else: "completed"
    result = if outcome == "failed", do: nil, else: outcome
    reason = if outcome == "skipped", do: "stale"

    eventually(fn ->
      match?(
        [
          ["award", ^status, ^count, ^result, ^reason, e, _, _, ^account],
          ["healthy", "completed", 1, "ok", nil, e, nil, _, ^account]
        ],
        jobs(id)
      )
    end)

    [[_, _, _, _, _, event, generation, run, _], _] = IO.inspect(jobs(id), label: id)
    assert_receive {:healthy, ^event}, 1000
    assert points(id) == if(outcome == "ok", do: [[account, event, points]], else: [])

    for attempt <- 1..count do
      assert_receive {:attempt, ^id, %{attempt: ^attempt, event_id: ^event, run_id: ^run}}, 1000
    end

    generation
  end

  def worker do
    {:ok, pid} =
      PgFlow.start_link(
        repo: Repo,
        cron_backend: :disabled,
        jobs: [DeliverJob],
        min_poll_interval: 50,
        max_poll_interval: 100
      )

    pid
  end
end

defmodule Scenarios do
  import Acceptance
  @key "commerce.order.completed"
  def run do
    :test = Mix.env()
    "h4_" <> _ = branch = System.fetch_env!("BRANCH_DB")
    Logger.configure(level: :error)
    Application.load(:goodbase)
    opts = Application.fetch_env!(:goodbase, Hooks)

    Application.put_env(
      :goodbase,
      Hooks,
      Keyword.merge(opts,
        providers: [Acceptance],
        delivery:
          {DeliveryAdapter, authorize: &Acceptance.allow/3, with_effect: &Acceptance.fence/3}
      )
    )

    {:ok, _} = Application.ensure_all_started(:goodbase)
    assert Repo.config()[:database] == "goodbase_#{branch}_test"
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    Process.register(self(), Shop.Adapter)

    Repo.query!(
      "CREATE TABLE orders(id text PRIMARY KEY, account_id text NOT NULL,total integer NOT NULL)"
    )

    %{user: user, account: a} = AuthorizationFixtures.member_with_template_role("owner")
    b = AccountsFixtures.account_fixture()
    AccountsFixtures.account_user_fixture(user, b, :owner)
    scope = AuthorizationFixtures.account_scope_fixture(user, a)
    control = AuthorizationFixtures.account_scope_fixture(user, b)

    %{generation: settings_generation} =
      enable(scope, "acme.settings", ~w(defaults updated receipt invited))

    %{generation: generation} = enable(scope, "acme.loyalty", ~w(discount award))
    %{children: 2} = Reconciler.repair()

    {:error, :undo_settings} =
      Repo.transact(fn ->
        settings(scope, %{}, "Europe/Paris")
        refute_received {:settings, _}
        {:error, :undo_settings}
      end)

    assert Repo.get!(Accounts.Account, a.id).time_zone == "Etc/UTC"
    settings(scope, %{}, "Europe/Paris")
    assert_receive {:settings, %{"time_zone" => "Europe/Paris"}}, 5000
    settings(scope, %{"time_zone" => "America/New_York"}, "America/New_York")
    assert_receive {:settings, %{"time_zone" => "America/New_York"}}, 5000
    settings(control, %{}, "Etc/UTC")
    assert Repo.get!(Accounts.Account, a.id).time_zone == "America/New_York"

    {:error, undone} =
      Repo.transact(fn ->
        {:ok, invited} =
          Accounts.invite_user_to_account(scope, "#{Ecto.UUID.generate()}@example.com", [])

        assert length(jobs(invited.id)) == 1
        refute_received {:invited, _, _}
        {:error, invited.id}
      end)

    assert Repo.get(Accounts.AccountUser, undone) == nil
    assert jobs(undone) == []

    {:ok, member} =
      Accounts.invite_user_to_account(scope, "#{Ecto.UUID.generate()}@example.com", [])

    aid = a.id
    mid = member.id
    assert Repo.get!(Accounts.AccountUser, mid).account_id == aid
    assert_receive {:invited, ^aid, %{"account_user_id" => ^mid}}, 5000

    {:ok, other} =
      Accounts.invite_user_to_account(control, "#{Ecto.UUID.generate()}@example.com", [])

    assert Repo.get!(Accounts.AccountUser, other.id).account_id == b.id
    assert jobs(other.id) == []
    {:ok, ref} = Live.subscribe(scope, @key)

    for attrs <- [%{"subtotal_cents" => 1000, "account_id" => b.id}, %{"subtotal_cents" => -1000}] do
      id = Ecto.UUID.generate()
      {:error, :invalid} = order(scope, attrs, id)
      assert saved(id) == [] and jobs(id) == []
    end

    {:error, rolled} =
      Repo.transact(fn ->
        id = buy(scope, 900)
        assert length(jobs(id)) == 2
        parent = self()
        spawn_link(fn -> send(parent, {:external, saved(id), jobs(id)}) end)
        assert_receive {:external, [], []}, 5000
        refute_received {:goodbase_signal, _, _, _}
        {:error, id}
      end)

    assert {[], [], []} == {saved(rolled), jobs(rolled), points(rolled)}
    first = buy(scope, 900)
    assert_receive {:goodbase_signal, ^ref, %{data: %{"order_id" => ^first}, id: event}, _}, 5000
    :ok = Live.unsubscribe(ref)
    large = buy(scope, 1800, nil, 2000)
    {:ok, new_ref} = Live.subscribe(scope, @key)
    other_order = buy(control, 1000)
    retry = buy(scope, 900, :retry)
    assert_receive {:goodbase_signal, ^new_ref, %{data: %{"order_id" => ^retry}}, _}, 5000
    :ok = Live.unsubscribe(new_ref)
    refute_received {:goodbase_signal, _, _, _}
    worker = worker()

    try do
      eventually(fn ->
        match?(
          [["receipt", "completed", 1, "ok", nil, _, ^settings_generation, _, ^aid]],
          jobs(mid)
        )
      end)

      IO.inspect(jobs(mid), label: mid)
      ^generation = finish(first, aid, 1)
      assert points(first) == [[aid, event, 9]]
      ^generation = finish(large, aid, 1, "ok", 18)
      healthy_only(other_order, b.id)
      queued(retry)
    after
      Supervisor.stop(worker)
    end

    release(retry, 1)
    worker = worker()

    try do
      ^generation = finish(retry, aid, 2)
      crash = buy(scope, 900, :interrupt)
      queued(crash)
      assert [[^aid, _, 9]] = points(crash)
      release(crash, 1)
      ^generation = finish(crash, aid, 2)
      fail = buy(scope, 900, :exhaust)
      for i <- 1..7, do: release(fail, i)
      ^generation = finish(fail, aid, 8, "failed")
      assert saved(fail) == [[aid, 900]]
      pending = buy(scope, 900, :retry)
      queued(pending)
      pending
    after
      Supervisor.stop(worker)
    end
    |> retire(scope, generation, first)

    refute_received {:settings, _}
    refute_received {:invited, _, _}
    refute_received {:healthy, _}
    refute_received {:attempt, _, _}

    summary =
      Repo.query!("""
      SELECT r.input->'target'->>'handler_id',count(*),sum(t.attempts_count)::integer
      FROM pgflow.runs r JOIN pgflow.step_tasks t USING(run_id)
      WHERE r.flow_slug='hooks_deliver' GROUP BY 1 ORDER BY 1
      """).rows

    assert summary == [["award", 8, 18], ["healthy", 10, 10], ["receipt", 1, 1]]

    [[version]] =
      Repo.query!("SELECT obj_description('acme_loyalty.schema_version'::regclass)").rows

    assert version == "AcmeLoyalty version=2"
    IO.puts("RESULT #{version} #{inspect(summary)}")
  end

  defp queued(id) do
    eventually(fn ->
      match?(
        [["award", _, 1, nil, _, _, _, _, _], ["healthy", "completed", 1, "ok", _, _, _, _, _]],
        jobs(id)
      ) and
        Repo.query!(
          "SELECT 1 FROM pgflow.step_tasks t JOIN pgflow.runs r USING(run_id) WHERE t.status='queued' AND r.input->'event'->'data'->>'order_id'=$1",
          [id]
        ).num_rows == 1
    end)
  end

  defp healthy_only(id, account) do
    eventually(fn ->
      match?([["healthy", "completed", 1, "ok", nil, _, nil, _, ^account]], jobs(id))
    end)

    [[_, _, _, _, _, event | _]] = IO.inspect(jobs(id), label: id)
    assert_receive {:healthy, ^event}, 1000
    assert points(id) == []
  end

  defp retire(pending, scope, old, first) do
    aid = scope.account.id
    held = buy(scope, 900)
    {:ok, _} = Activation.disable(scope, "acme.loyalty", 1)
    %{children: 2} = Reconciler.repair()
    disabled = buy(scope, 1000)
    %{generation: fresh} = enable(scope, "acme.loyalty", ~w(discount award), 2)
    refute fresh == old
    release(pending, 1)
    renewed = buy(scope, 900)
    worker = worker()

    try do
      ^old = finish(held, aid, 1, "skipped")
      ^old = finish(pending, aid, 2, "skipped")
      healthy_only(disabled, aid)
      ^fresh = finish(renewed, aid, 1)
      assert [[^aid, _, 9]] = points(first)
    after
      Supervisor.stop(worker)
    end

    {:ok, _} = Activation.disable(scope, "acme.loyalty", 3)
    {:ok, _} = Activation.disable(scope, "acme.settings", 1)
    %{children: 0} = Reconciler.repair()
  end
end

Scenarios.run()
