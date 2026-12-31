defmodule GoodBase.Hooks.TransportTest do
  use GoodBase.DataCase, async: false
  use Mimic

  alias GoodBase.Hooks.{
    Binding,
    DeliverJob,
    DeliveryAdapter,
    Dispatcher,
    Event,
    Live,
    Rule,
    Signals,
    Target
  }

  alias GoodBase.Hooks.Live.Subscription
  alias GoodBase.HooksFixtures
  alias GoodBase.HooksFixtures.{CommerceSource, Domain, FakeActivation, FakeAdmission, FakeRules}
  alias PgFlow.Schema.Run

  @key "commerce.order.completed"
  @plugin "acme.loyalty"
  @payload %{"order_id" => "one", "total_cents" => 900}

  defmodule TwoKeys do
    @behaviour GoodBase.Hooks.Source
    def hooks do
      [_, d] = CommerceSource.hooks()
      [d, %{d | key: "commerce.order.cancelled"}]
    end
  end

  defmodule FaultyBus do
    @behaviour Phoenix.PubSub.Adapter
    alias Phoenix.PubSub.PG2
    defdelegate child_spec(opts), to: PG2
    defdelegate node_name(name), to: PG2
    defdelegate direct_broadcast(name, node, topic, message, dispatcher), to: PG2

    def broadcast(_, _, _, _) do
      if Process.put(__MODULE__, true), do: :ok, else: throw(:unavailable)
    end
  end

  defmodule Silent do
    @behaviour GoodBase.Hooks.Source
    def hooks do
      [_, d] = CommerceSource.hooks()
      [%{d | observation: :none}]
    end
  end

  defmodule Bindings do
    @behaviour GoodBase.Hooks.Activation
    def select(account, handlers, agent) do
      binding = Agent.get(agent, & &1)

      {:ok,
       for(h <- handlers, binding.account_id == account, do: {{h.key, h.owner, h.id}, binding})}
    end

    def current?(b, _, agent), do: Agent.get(agent, &(&1 == b))
  end

  defmodule Provider do
    @behaviour GoodBase.Hooks.Observer
    def handle(event, _) do
      key = DeliverJob.execution().effect_key

      if :ets.insert_new(__MODULE__, {key, event.id}),
        do: raise("lost acknowledgement"),
        else: {:error, :duplicate}
    end
  end

  defmodule Observer do
    @behaviour GoodBase.Hooks.Observer
    def handle(_, %{handler_id: "block"}) do
      send(Process.whereis(__MODULE__), {:blocked, self()})

      receive do
        :complete -> :ok
      end
    end

    def handle(event, t) do
      send(
        Process.whereis(__MODULE__),
        {:handled, event.id, t.handler_id, DeliverJob.execution()}
      )

      case Process.get(:decision, :ok) do
        :crash -> raise "private canary"
        result -> result
      end
    end
  end

  setup do
    Enum.each(Live.children(), &start_supervised!/1)
    Process.register(self(), Observer)
    a = HooksFixtures.account(GoodBase.AccountsFixtures.account_fixture().id)
    FakeActivation.enable(a.account_id, @plugin, ["award", "discount"])
    policy = fn scope, key, _ -> scope.account.id == a.account_id and key == @key end
    %{a: a, rt: runtime(policy)}
  end

  defp fixture_gate(_, _, deliver), do: deliver.()

  defp runtime(policy, handlers \\ []) do
    Process.put(:handlers, handlers)

    HooksFixtures.runtime!(
      providers: [Domain],
      delivery: {DeliveryAdapter, [authorize: policy, with_effect: &fixture_gate/3]}
    )
  end

  defp handler(id, mode),
    do: %{Domain.handler(:emit, id) | key: @key, callback: Observer, mode: mode}

  defp emit(rt, a, payload \\ @payload), do: Dispatcher.emit(rt, a, @key, payload)
  defp commit(rt, a), do: Repo.transact(fn -> with :ok <- emit(rt, a), do: {:ok, :done} end)
  defp runs, do: Repo.all(from r in Run, where: r.flow_slug == "hooks_deliver")
  defp attempt(run, n, rt), do: DeliverJob.run(run.input, %{run_id: run.run_id, attempt: n}, rt)

  test "one committed signal shares identity with pinned JSON, rollback discards both", %{
    a: a,
    rt: rt
  } do
    assert {:ok, ref} = Live.subscribe(rt, a.scope, @key, nil)
    assert {:ok, ^ref} = Live.subscribe(rt, a.scope, @key, nil)
    assert {:error, :unauthorized} = Live.subscribe(rt, HooksFixtures.account().scope, @key, nil)

    assert {:error, :undo} =
             Repo.transaction(fn ->
               assert {:ok, :done} = commit(rt, a)
               assert [_] = runs()
               refute_received {:goodbase_signal, _, _, _}
               Repo.rollback(:undo)
             end)

    assert [] == runs()
    assert {:ok, :done} = commit(rt, a)
    assert_receive {:goodbase_signal, ^ref, signal, %{version: 1}}, 1000
    assert [run] = runs()
    assert {:ok, e, t} = Signals.decode(rt, run.input)
    assert signal.id == e.id
    assert signal.time == DateTime.to_iso8601(e.occurred_at)
    assert signal.data == @payload
    assert t.handler_id == "award"
    assert %{"outcome" => "ok"} = attempt(run, 1, rt)
    assert %{"outcome" => "ok"} = attempt(run, 2, rt)
    assert_received {:points, _, 9}
    refute_received {:points, _, _}
    FakeActivation.disable(a.account_id, @plugin)
    FakeActivation.enable(a.account_id, @plugin, ["award"])
    assert %{"outcome" => "skipped"} = attempt(run, 3, rt)
    assert :ok = Live.unsubscribe(ref)
    assert :ok = Live.unsubscribe(ref)
    refute_received {:goodbase_signal, _, _, _}
  end

  test "closed schema rejects mixed, altered and oversized envelopes", %{a: a, rt: rt} do
    assert {:error, %{code: :staging_failed}} =
             Repo.transact(fn ->
               emit(rt, a, %{@payload | "order_id" => String.duplicate("x", 65_536)})
             end)

    assert [] == runs()
    assert {:ok, :done} = commit(rt, a)
    [run] = runs()
    i = run.input

    for bad <- [
          Map.put(i, "scope", %{}),
          put_in(i, ["target", "rule"], %{}),
          put_in(i, ["event", "source"], "/spoof"),
          put_in(i, ["event", "version"], 2),
          put_in(i, ["event", "data", "extra"], true)
        ] do
      assert %{"outcome" => "rejected"} = attempt(%{run | input: bad}, 1, rt)
    end
  end

  test "permanent handler and independent retry share one occurrence", %{a: a} do
    rt = runtime(nil, [handler("refresh", :live), handler("notify", :durable)])
    target = %Target{owner: :host, handler_id: "refresh", mode: :live}
    start_supervised!(Live.consumer(rt, a.account_id, @key, target))
    assert {:ok, :done} = commit(rt, a)
    assert_receive {:handled, id, "refresh", nil}, 1000
    assert [_, _] = rows = runs()
    assert Enum.all?(rows, &(&1.input["event"]["id"] == id))
    run = Enum.find(rows, &(&1.input["target"]["handler_id"] == "notify"))
    Process.put(:decision, :crash)
    assert_raise RuntimeError, "hook delivery failed", fn -> attempt(run, 1, rt) end
    assert_received {:handled, ^id, "notify", %{effect_key: key, attempt: 1}}
    Process.put(:decision, {:error, :duplicate})
    assert %{"outcome" => "duplicate"} = attempt(run, 2, rt)
    assert_received {:handled, ^id, "notify", %{effect_key: ^key, attempt: 2}}
    assert is_nil(DeliverJob.execution())
    Process.put(:decision, {:error, {:reject, :forbidden}})
    assert %{"reason" => "forbidden"} = attempt(run, 3, rt)
    refute_received {:handled, _, "refresh", _}
  end

  test "second enqueue failure aborts first insert", %{a: a} do
    rt = runtime(nil, [handler("notify", :durable)])

    expect(PgFlow, :enqueue, fn job, input ->
      Mimic.call_original(PgFlow, :enqueue, [job, input])
    end)

    expect(PgFlow, :enqueue, fn _, _ ->
      assert [_] = runs()
      {:error, :unavailable}
    end)

    assert {:error, %{code: :staging_failed}} = commit(rt, a)
    assert [] == runs()
  end

  test "compiled queue and step match the job contract" do
    %{slug: :hooks_deliver, flow_type: :job, steps: [step]} = DeliverJob.__pgflow_definition__()

    assert %{slug: :hooks_deliver, depends_on: [], max_attempts: 8, base_delay: 30, timeout: 60} =
             step

    assert [["job", 8, 30, 60, 8, 30, 60]] =
             Repo.query!("""
             SELECT f.flow_type,f.opt_max_attempts,f.opt_base_delay,f.opt_timeout,
                    s.opt_max_attempts,s.opt_base_delay,s.opt_timeout
             FROM pgflow.flows f JOIN pgflow.steps s USING (flow_slug)
             WHERE f.flow_slug='hooks_deliver' AND s.step_slug=f.flow_slug
             """).rows
  end

  test "a mapped rule survives JSON and is fenced by revision", %{a: a} do
    template = %{handler("marker", :durable) | callback: FakeRules}

    rule = %Rule{
      account_id: a.account_id,
      id: Ecto.UUID.generate(),
      revision: 3,
      priority: 20,
      action_id: "marker",
      inputs: %{"value" => 5}
    }

    state = %{actions: %{{@key, "marker"} => template}, rows: %{@key => [rule]}}

    rt =
      HooksFixtures.runtime!(
        delivery: {DeliveryAdapter, [with_effect: &fixture_gate/3]},
        rules: {FakeRules, state}
      )

    assert {:ok, :done} = commit(rt, a)
    run = Enum.find(runs(), & &1.input["target"]["rule"])
    assert %{"outcome" => "ok"} = attempt(run, 1, rt)
    assert_received {:rule, _, %{rule: ^rule}}
    FakeRules.invalidate(rule)
    assert %{"outcome" => "skipped"} = attempt(run, 2, rt)
    refute_received {:rule, _, _}
  end

  test "revocation stops the monitored observer before forwarding", %{a: a} do
    allowed = :atomics.new(1, [])
    rt = runtime(fn _, _, _ -> :atomics.get(allowed, 1) == 0 end)
    assert {:ok, ref} = Live.subscribe(rt, a.scope, @key, nil)
    Task.async(fn -> Live.unsubscribe(ref) end) |> Task.await()
    assert {:ok, :done} = commit(rt, a)
    assert_receive {:goodbase_signal, ^ref, _, _}, 1000
    :atomics.put(allowed, 1, 1)
    assert {:ok, :done} = commit(rt, a)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1000
    refute_received {:goodbase_signal, ^ref, _, _}
  end

  test "unavailable activation retries and suspension preserves the intent", %{rt: rt, a: a} do
    assert {:ok, :done} = commit(rt, a)
    [run] = runs()
    FakeActivation.fail()
    assert_raise RuntimeError, "hook delivery failed", fn -> attempt(run, 1, rt) end
    FakeActivation.recover()

    Repo.update_all(from(x in GoodBase.Accounts.Account, where: x.id == ^a.account_id),
      set: [status: :suspended]
    )

    assert_raise RuntimeError, "hook delivery failed", fn -> attempt(run, 2, rt) end
    refute_received {:points, _, _}
  end

  test "a known event with no routes succeeds without staging", %{a: a} do
    rt =
      HooksFixtures.runtime!(
        sources: [Silent],
        admission: {FakeAdmission, []},
        delivery: {DeliveryAdapter, []}
      )

    assert {:ok, :done} = commit(rt, a)
    assert [] == runs()
  end

  test "deployment skew retries an enabled target without retargeting", %{rt: rt, a: a} do
    assert {:ok, :done} = commit(rt, a)
    [run] = runs()

    skew =
      HooksFixtures.runtime!(
        admission: {FakeAdmission, []},
        delivery: {DeliveryAdapter, []}
      )

    assert_raise RuntimeError, "hook delivery failed", fn -> attempt(run, 1, skew) end
    FakeActivation.disable(a.account_id, @plugin)
    assert %{"outcome" => "skipped"} = attempt(run, 2, skew)
    refute_received {:points, _, _}
  end

  test "a rotated plugin audience cannot follow the new binding", %{a: a} do
    binding = %Binding{
      account_id: a.account_id,
      plugin_id: @plugin,
      generation: Ecto.UUID.generate()
    }

    agent = start_supervised!({Agent, fn -> binding end})
    h = %{handler("refresh", :live) | owner: {:plugin, @plugin}}

    rt =
      HooksFixtures.runtime!(
        admission: {FakeAdmission, [h]},
        activation: {Bindings, agent},
        delivery:
          {DeliveryAdapter, [authorize: fn _, _, _ -> true end, with_effect: &fixture_gate/3]}
      )

    t = %Target{handler_id: h.id, mode: :live, owner: h.owner, binding: binding}
    assert {:ok, ref} = Live.subscribe(rt, a.scope, @key, t)
    assert {:ok, host} = Live.subscribe(rt, a.scope, @key, nil)
    assert {:ok, :done} = commit(rt, a)
    assert_receive {:goodbase_signal, ^ref, %{id: id}, _}
    assert_receive {:goodbase_signal, ^host, %{id: ^id}, _}
    [{child, _}] = Registry.lookup(Subscription, {self(), ref})
    :sys.suspend(child)
    next = %{binding | generation: Ecto.UUID.generate()}

    try do
      assert {:ok, :done} = commit(rt, a)
      assert_receive {:goodbase_signal, ^host, _, _}, 1000
      Agent.update(agent, fn _ -> next end)
    after
      :sys.resume(child)
    end

    assert_receive {:DOWN, ^ref, :process, ^child, :normal}, 1000
    assert {:error, :unauthorized} = Live.subscribe(rt, a.scope, @key, t)
    assert {:ok, new} = Live.subscribe(rt, a.scope, @key, %{t | binding: next})
    assert {:ok, :done} = commit(rt, a)
    assert_receive {:goodbase_signal, ^host, %{id: fresh}, _}, 1000
    assert_receive {:goodbase_signal, ^new, %{id: ^fresh}, _}, 1000
    refute_received {:goodbase_signal, ^ref, _, _}
  end

  test "racing runs recover a lost provider acknowledgement with one effect", %{a: a} do
    :ets.new(Provider, [:public, :named_table])
    rt = runtime(nil, [%{handler("credit", :durable) | callback: Provider}])
    assert {:ok, :done} = commit(rt, a)
    run = Enum.find(runs(), &(&1.input["target"]["handler_id"] == "credit"))

    results =
      1..2
      |> Task.async_stream(fn _ ->
        try do
          attempt(%{run | run_id: Ecto.UUID.generate()}, 1, rt)
        rescue
          RuntimeError -> :retry
        end
      end)
      |> Enum.to_list()

    assert {:ok, :retry} in results
    assert {:ok, %{"outcome" => "duplicate"}} in results
    assert %{"outcome" => "duplicate"} = attempt(run, 2, rt)
    assert :ets.info(Provider, :size) == 1
  end

  test "a later Multi failure discards runs and live observations", %{a: a, rt: rt} do
    {:ok, ref} = Live.subscribe(rt, a.scope, @key, nil)

    multi =
      Ecto.Multi.new()
      |> Ecto.Multi.run(:emit, fn _, _ ->
        with :ok <- emit(rt, a), do: {:ok, :staged}
      end)
      |> Ecto.Multi.run(:later, fn _, %{emit: :staged} ->
        assert [_] = runs()
        {:error, :abort}
      end)

    assert {:error, :later, :abort, %{emit: :staged}} = Repo.transact(multi)
    assert [] == runs()
    assert {:ok, :done} = commit(rt, a)
    [run] = runs()
    assert_receive {:goodbase_signal, ^ref, signal, _}
    assert signal.id == run.input["event"]["id"]
  end

  test "seven-day pruning preserves pending work", %{rt: rt, a: a} do
    assert {:ok, :done} = commit(rt, a)
    [old] = runs()

    Repo.query!(
      "UPDATE pgflow.runs SET status='completed', completed_at=now()-interval '8 days',started_at=now()-interval '9 days' WHERE run_id=$1",
      [Ecto.UUID.dump!(old.run_id)]
    )

    assert {:ok, :done} = commit(rt, a)
    Repo.query!("SELECT pgflow.prune_data_older_than(interval '7 days',ARRAY['hooks_deliver'])")
    assert [%{status: "started"}] = runs()
  end

  test "PubSub restart ends ephemeral observations and restores permanent delivery", %{a: a} do
    bus = {Phoenix.PubSub, name: __MODULE__}
    start_supervised!(bus)
    Process.put(:handlers, [handler("refresh", :live)])

    rt =
      HooksFixtures.runtime!(
        providers: [Domain],
        admission: {FakeAdmission, []},
        delivery: {DeliveryAdapter, [pubsub: __MODULE__, authorize: fn _, _, _ -> true end]}
      )

    target = %Target{owner: :host, handler_id: "refresh", mode: :live}
    start_supervised!(Live.consumer(rt, a.account_id, @key, target))
    {:ok, ref} = Live.subscribe(rt, a.scope, @key, nil)
    assert {:ok, :done} = commit(rt, a)
    assert_receive {:goodbase_signal, ^ref, %{id: first}, _}, 1000
    assert_receive {:handled, ^first, "refresh", nil}, 1000

    :ok = stop_supervised(Supervisor.child_spec(bus, []).id)
    start_supervised!(bus)
    assert_receive {:DOWN, ^ref, :process, _, _}, 6500
    await_registration(140)
    {:ok, new} = Live.subscribe(rt, a.scope, @key, nil)
    assert {:ok, :done} = commit(rt, a)
    assert_receive {:goodbase_signal, ^new, %{id: next}, _}, 1000
    assert_receive {:handled, ^next, "refresh", nil}, 1000
    refute_received {:goodbase_signal, ^ref, _, _}
  end

  defp await_registration(0), do: assert(Registry.count(__MODULE__) == 1)

  defp await_registration(tries) do
    unless Registry.count(__MODULE__) == 1 do
      receive do
      after
        50 -> await_registration(tries - 1)
      end
    end
  end

  test "a failed broadcast does not suppress the next audience or durable intent", %{a: a} do
    start_supervised!({Phoenix.PubSub, name: __MODULE__, adapter: FaultyBus})

    binding = %Binding{
      account_id: a.account_id,
      plugin_id: @plugin,
      generation: Ecto.UUID.generate()
    }

    agent = start_supervised!({Agent, fn -> binding end})
    h = %{handler("refresh", :live) | owner: {:plugin, @plugin}}
    Process.put(:handlers, [handler("credit", :durable)])

    rt =
      HooksFixtures.runtime!(
        providers: [Domain],
        admission: {FakeAdmission, [h]},
        activation: {Bindings, agent},
        delivery:
          {DeliveryAdapter,
           [pubsub: __MODULE__, with_effect: &fixture_gate/3, authorize: fn _, _, _ -> true end]}
      )

    target = %Target{handler_id: h.id, mode: :live, owner: h.owner, binding: binding}
    {:ok, plugin} = Live.subscribe(rt, a.scope, @key, target)
    {:ok, account} = Live.subscribe(rt, a.scope, @key, nil)
    event = [:goodbase, :hooks, :publish]
    telemetry = :telemetry_test.attach_event_handlers(self(), [event])
    on_exit(fn -> :telemetry.detach(telemetry) end)
    assert {:ok, :done} = commit(rt, a)
    assert [run] = runs()
    assert_received {^event, ^telemetry, _, %{outcome: :dropped}}
    assert_received {^event, ^telemetry, _, %{outcome: :accepted}}
    assert_receive {:goodbase_signal, ref, %{id: id}, _}, 1000
    assert ref in [plugin, account]
    assert run.input["event"]["id"] == id
    refute_received {:goodbase_signal, _, _, _}
  end

  test "different keys can use the same host handler id on one supervisor", %{a: a} do
    [d1, d2] = TwoKeys.hooks()
    Process.put(:handlers, for(d <- [d1, d2], do: %{handler("refresh", :live) | key: d.key}))

    rt =
      HooksFixtures.runtime!(
        sources: [TwoKeys],
        providers: [Domain],
        admission: {FakeAdmission, []},
        delivery: {DeliveryAdapter, []}
      )

    t = %Target{owner: :host, mode: :live, handler_id: "refresh"}
    for d <- [d1, d2], do: start_supervised!(Live.consumer(rt, a.account_id, d.key, t))

    for d <- [d1, d2] do
      assert {:ok, :done} =
               Repo.transact(fn ->
                 :ok = Dispatcher.emit(rt, a, d.key, @payload)
                 {:ok, :done}
               end)

      assert_receive {:handled, _, "refresh", nil}, 1000
    end
  end

  test "an overloaded owner loses the observation while the durable intent survives", %{
    a: a,
    rt: rt
  } do
    event = [:goodbase, :hooks, :observe]
    telemetry = :telemetry_test.attach_event_handlers(self(), [event])
    on_exit(fn -> :telemetry.detach(telemetry) end)
    {:ok, ref} = Live.subscribe(rt, a.scope, @key, nil)
    for _ <- 1..101, do: send(self(), :backlog)
    assert {:ok, :done} = commit(rt, a)
    assert_receive {^event, ^telemetry, _, %{outcome: :overload}}, 1000
    refute_received {:goodbase_signal, ^ref, _, _}
    assert [_] = runs()
  end

  test "the host fence can veto a still-current selection before invocation", %{a: a} do
    gate = fn event, t, _dispatch ->
      send(self(), {:fence, event.account_id, t.handler_id})
      {:error, :stale_binding}
    end

    rt = HooksFixtures.runtime!(delivery: {DeliveryAdapter, [with_effect: gate]})
    assert {:ok, :done} = commit(rt, a)
    [run] = runs()
    assert %{"outcome" => "skipped"} = attempt(run, 1, rt)
    assert_received {:fence, _, "award"}
    refute_received {:points, _, _}
  end

  test "plugin and rule observers require an explicit effect gate" do
    assert_raise ArgumentError, ~r/with_effect/, fn ->
      HooksFixtures.runtime!(delivery: {DeliveryAdapter, []})
    end

    action = %{handler("marker", :durable) | callback: FakeRules}
    state = %{actions: %{{@key, "marker"} => action}, rows: %{}}

    assert_raise ArgumentError, ~r/with_effect/, fn ->
      HooksFixtures.runtime!(
        admission: {FakeAdmission, []},
        rules: {FakeRules, state},
        delivery: {DeliveryAdapter, []}
      )
    end
  end

  test "a new credential on the same owner cannot inherit the old scope", %{a: a} do
    revoked = :atomics.new(1, [])

    rt =
      runtime(fn scope, _, _ ->
        scope.assigns[:credential] != "new" or :atomics.get(revoked, 1) == 0
      end)

    {:ok, old} = Live.subscribe(rt, a.scope, @key, nil)
    scope = %{a.scope | assigns: %{credential: "new"}}
    assert {:ok, new} = Live.subscribe(rt, scope, @key, nil)
    refute new == old
    :atomics.put(revoked, 1, 1)
    assert {:ok, :done} = commit(rt, a)
    assert_receive {:DOWN, ^new, :process, _, :normal}, 1000
    refute_received {:goodbase_signal, _, _, _}
  end

  test "a registry outage leaves cancellation safe and resubscription retryable", %{rt: rt, a: a} do
    {:ok, ref} = Live.subscribe(rt, a.scope, @key, nil)
    :ok = stop_supervised(Live)
    assert_receive {:DOWN, ^ref, :process, _, _}, 1000
    assert :ok = Live.unsubscribe(ref)
    assert {:error, :unavailable} = Live.subscribe(rt, a.scope, @key, nil)
    start_supervised!(Live)
    assert {:ok, new} = Live.subscribe(rt, a.scope, @key, nil)
    refute new == ref
  end

  test "a spent monitor is never returned while Registry is still cleaning up", %{a: a, rt: rt} do
    {:ok, ref} = Live.subscribe(rt, a.scope, @key, nil)
    [{child, _}] = Registry.lookup(Subscription, {self(), ref})
    [{_, partition, _, _}] = Supervisor.which_children(Subscription)
    :sys.suspend(partition)

    try do
      Process.exit(child, :kill)
      assert_receive {:DOWN, ^ref, :process, ^child, :killed}
      assert {:ok, new} = Live.subscribe(rt, a.scope, @key, nil)
      refute new == ref
      assert {:ok, :done} = commit(rt, a)
      assert_receive {:goodbase_signal, ^new, _, _}, 1000
    after
      :sys.resume(partition)
    end
  end

  test "consumer death stops a blocked observer", %{a: a} do
    rt = runtime(nil, [handler("block", :live)])
    t = %Target{owner: :host, handler_id: "block", mode: :live}
    child = start_supervised!(Live.consumer(rt, a.account_id, @key, t))
    assert {:ok, :done} = commit(rt, a)
    assert_receive {:blocked, task}, 1000
    ref = Process.monitor(task)
    Process.exit(child, :kill)
    assert_receive {:DOWN, ^ref, :process, ^task, _}, 1000
  end

  test "effect identity separates handlers, generations and revisions" do
    account = "00000000-0000-4000-8000-000000000001"
    e = %Event{id: "00000000-0000-4000-8000-000000000002", account_id: account}
    host = %Target{owner: :host, handler_id: "award", mode: :durable}
    assert Signals.effect_key(e, host) == "GDiGsEuyBUwVPUr63v1mMjHCcodYO-L4xAYPuC5LHLA"
    refute Signals.effect_key(e, host) == Signals.effect_key(e, %{host | handler_id: "another"})
    b = %Binding{account_id: account, plugin_id: @plugin, generation: Ecto.UUID.generate()}
    plugin = %{host | owner: {:plugin, @plugin}, binding: b}

    refute Signals.effect_key(e, plugin) ==
             Signals.effect_key(e, %{plugin | binding: %{b | generation: Ecto.UUID.generate()}})

    rule = %Rule{account_id: account, id: Ecto.UUID.generate(), revision: 1, action_id: "award"}
    target = %{host | owner: {:rule, rule.id}, rule: rule}

    refute Signals.effect_key(e, target) ==
             Signals.effect_key(e, %{target | rule: %{rule | revision: 2}})
  end

  test "temporary authorization errors allow a later retry", %{a: a} do
    rt = runtime(fn _, _, _ -> {:error, :database} end)
    assert {:error, :unavailable} = Live.subscribe(rt, a.scope, @key, nil)
  end

  test "healthy subscriptions survive repeated checks without duplicate deliveries", %{a: a} do
    rt = runtime(fn _, _, _ -> true end, [handler("refresh", :live)])
    t = %Target{owner: :host, handler_id: "refresh", mode: :live}
    consumer = start_supervised!(Live.consumer(rt, a.account_id, @key, t))
    {:ok, ref} = Live.subscribe(rt, a.scope, @key, nil)
    assert {:ok, :done} = commit(rt, a)
    assert_receive {:goodbase_signal, ^ref, %{id: first}, _}, 1000
    assert_receive {:handled, ^first, "refresh", nil}, 1000

    [{subscriber, _}] = Registry.lookup(Subscription, {self(), ref})

    for pid <- [consumer, subscriber] do
      send(pid, :check)
      send(pid, :check)
      _ = :sys.get_state(pid)
    end

    refute_received {:DOWN, ^ref, :process, _, _}
    for _ <- 1..2, do: assert({:ok, :done} = commit(rt, a))
    assert_receive {:goodbase_signal, ^ref, %{id: second}, _}, 1000
    assert_receive {:goodbase_signal, ^ref, %{id: third}, _}, 1000
    assert_receive {:handled, ^second, "refresh", nil}, 1000
    assert_receive {:handled, ^third, "refresh", nil}, 1000
    refute_received {:handled, ^second, "refresh", nil}
  end
end
