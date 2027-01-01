defmodule GoodBase.Runtime.Production.EventBufferTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Fixtures
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{EventBuffer, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.EventBuffer.Admission

  @secret "secret-raw-input"
  @aliases %{{"Settings", "save"} => "orders.save"}

  setup tags do
    {scenario, []} =
      Code.eval_file("../../../../fixtures/production/scenario_helper.exs", __DIR__)

    accounts = Enum.map(scenario.policy[:accounts], &Map.put(&1, :aliases, @aliases))
    limits = Map.get(tags, :limits, %{})

    {:ok, policy} =
      Policy.parse(Keyword.merge(scenario.policy, accounts: accounts, limits: limits))

    pin = Policy.pin(policy)
    time = :atomics.new(2, [])
    runtime = scenario.trigger.runtime_id

    sources = %{pin: fn -> pin end, ledger_ready: fn -> :ok end, inactive: fn -> [] end}
    clock = fn -> :atomics.get(time, 2) end
    lease = start_supervised!({Lease, policy: policy, sources: sources, clock: clock})

    opts = [
      policy: policy,
      lease: lease,
      runtime_id: runtime,
      capacity: Map.get(tags, :capacity, 512),
      clock: fn -> :atomics.get(time, 1) end,
      grace_ms: Map.get(tags, :grace, 0),
      utc: fn -> DateTime.add(scenario.now, :atomics.get(time, 1), :microsecond) end
    ]

    server = start_supervised!({EventBuffer, opts})

    [a, b] =
      Enum.map(scenario.principals, fn p ->
        id = p.account_id

        {:ok, binding} = EventBuffer.bind(server, id)

        context = %{
          deployment: pin.deployment,
          runtime_id: runtime,
          epoch: binding.epoch,
          account_id: id,
          root_id: handle("root_", 1)
        }

        grant = fn op ->
          request =
            TenantGrant.bind(
              %{
                deployment: pin.deployment,
                operation: op,
                reason: :investigation,
                runtime_id: runtime
              },
              p
            )

          {:ok, grant} = TenantGrant.read(policy, pin, request, p, scenario.now)
          grant
        end

        %{
          binding: binding,
          context: context,
          lease: lease,
          list: grant.(:observations),
          get: grant.(:observation),
          server: server
        }
      end)

    %{server: server, time: time, a: a, b: b, opts: opts}
  end

  defp handle(prefix, n),
    do: prefix <> String.pad_leading(String.downcase(Integer.to_string(n, 16)), 32, "0")

  defp native(us), do: System.convert_time_unit(us, :microsecond, :native)

  defp frame(tenant, n, span \\ handle("sp_", 1)),
    do: %{root: tenant.context.root_id, span: span, emitter: handle("em_", 1), seq: n}

  defp input("point") do
    metadata = %{
      type: :ecto_sql_query,
      repo: GoodBase.Repo,
      query: "SELECT " <> @secret,
      params: [@secret],
      result: {:ok, @secret}
    }

    {:query, %{total_time: native(12_000), query_time: native(10_000)}, metadata}
  end

  defp input("start"), do: {{:live_view, "Settings", "save"}, :start, nil, nil}
  defp input("stop"), do: {{:live_view, "Settings", "save"}, :stop, 940_000, nil}
  defp input("exception"), do: {{:live_view, "Settings", "save"}, :exception, 940_000, nil}

  defp stage(tenant, phase, n),
    do: Fixtures.record(tenant.binding, frame(tenant, n), input(phase))

  defp charge(%{token: {table, ref}}, reason),
    do: Admission.charge(Admission.lookup(table, ref), reason)

  defp list(tenant, opts \\ %{}) do
    assert {:ok, result} = EventBuffer.list(tenant.server, tenant.list, opts)
    result
  end

  defp capture(tenant) do
    assert :ok = stage(tenant, "start", 1)
    assert :ok = stage(tenant, "stop", 3)
    list(tenant)
  end

  test "binding an unknown account is refused", %{a: a} do
    assert {:error, :unbound} = EventBuffer.bind(a.server, Ecto.UUID.generate())
  end

  test "untrusted collector frames and inputs never enter slots", %{a: a} do
    {source, :start, nil, nil} = input("start")
    good = frame(a, 1)

    for {binding, bad, data} <- [
          {a.binding, %{good | seq: 0}, input("start")},
          {a.binding, %{good | span: @secret}, input("start")},
          {a.binding, %{good | emitter: handle("sp_", 1)}, input("start")},
          {%{a.binding | anchor_us: -1}, good, input("start")},
          {a.binding, good, {put_elem(source, 0, :live_socket), :start, nil, nil}},
          {a.binding, good, {source, :point, nil, nil}},
          {a.binding, good, {source, :stop, -1, nil}},
          {a.binding, good, {source, :exception, 1, @secret}},
          {a.binding, good, {:query, %{}, %{type: :ecto_sql_query, repo: __MODULE__}}}
        ] do
      assert {:error, :projection} = Fixtures.record(binding, bad, data)
    end

    assert :ets.info(:sys.get_state(a.server).ingress.slots, :size) == 0
    assert %{observations: [], losses: %{projection: 9}} = list(a)
  end

  @tag grace: 500
  test "interleaved same-root accounts seal independently with private, stable ranks", c do
    %{a: a, b: b} = c
    assert :ok = stage(a, "start", 1)
    assert :ok = stage(b, "start", 1)
    assert :ok = stage(a, "point", 2)
    assert :ok = stage(b, "exception", 4)
    assert :ok = stage(a, "stop", 3)
    assert list(a).observations == []
    :atomics.put(c.time, 1, 499_999)
    assert :ok = stage(a, "point", 5)
    assert list(a).observations == []
    :atomics.put(c.time, 1, 500_000)
    [cut] = list(a).observations
    [foreign] = list(b).observations
    assert cut.action == "orders.save"
    assert cut.terminal.duration_us == 940_000
    assert foreign.terminal.phase == "exception"
    refute cut.observation_id == foreign.observation_id
    assert {:ok, detail} = EventBuffer.get(c.server, a.get, cut.observation_id, cut.revision)
    assert Enum.map(detail.events, & &1["seq"]) == ~w(1 2 3 4)
    assert Enum.map(detail.events, & &1["emitter_seq"]) == ~w(1 2 3 4)
    assert Enum.at(detail.events, 1)["attrs"]["query_us"] == 10_000
    refute Jason.encode!(detail) =~ @secret
    assert :ok = stage(a, "point", 6)
    assert {:ok, ^detail} = EventBuffer.get(c.server, a.get, cut.observation_id)
    assert %{late: 1} = list(a).losses
    assert %{} == list(b).losses

    for id <- [foreign.observation_id, "unknown"] do
      assert {:error, :not_found} = EventBuffer.get(c.server, a.get, id)
    end

    assert {:error, :not_found} = EventBuffer.get(c.server, a.list, cut.observation_id)

    assert {:error, :not_found} =
             EventBuffer.list(c.server, %{a.list | policy: %{a.list.policy | generation: 8}})

    assert {:error, :not_found} =
             EventBuffer.list(c.server, %{a.list | expires_at: a.list.issued_at})
  end

  @tag capacity: 2
  test "paused writer has bounded safe slots, no per-event messages and attributable losses", c do
    state = :sys.get_state(c.server)
    :sys.suspend(c.server)

    try do
      assert :ok = stage(c.a, "start", 1)
      assert :ok = stage(c.a, "point", 2)
      assert {:error, :ingress_busy} = stage(c.a, "point", 3)
      slots = :ets.tab2list(state.ingress.slots)
      assert length(slots) == 2
      refute :erlang.term_to_binary(slots) =~ @secret
      assert {:message_queue_len, n} = Process.info(c.server, :message_queue_len)
      assert n <= 1
    after
      :sys.resume(c.server)
    end

    assert list(c.a).losses == %{ingress_busy: 1}
    assert :ok = stage(c.a, "stop", 4)
    assert [%{coverage: %{dropped: 1}}] = list(c.a).observations
    assert list(c.b).losses == %{}
  end

  @tag limits: %{account_events: 2, history_seconds: 1}
  test "intersecting eviction changes revision, then TTL removes the handle", c do
    a = c.a
    [cut] = capture(a).observations
    :atomics.put(c.time, 1, 1)
    assert :ok = stage(%{a | context: %{a.context | root_id: handle("root_", 2)}}, "start", 5)

    assert {:error, :snapshot_changed} =
             EventBuffer.get(c.server, a.get, cut.observation_id, cut.revision)

    assert {:ok, %{coverage: %{evicted: 1}, events: [%{"seq" => "2"}]}} =
             EventBuffer.get(c.server, a.get, cut.observation_id)

    :atomics.put(c.time, 1, 1_000_000)
    assert {:error, :not_found} = EventBuffer.get(c.server, a.get, cut.observation_id)
    assert %{eviction: 1, expired: 1} = list(a).losses
  end

  @tag limits: %{node_roots: 1}
  test "shared root pressure drops new work without evicting another account", c do
    page = capture(c.a)
    assert %{observations: [], losses: %{capacity: 1, unconfirmed: 1}} = capture(c.b)
    assert page == list(c.a)
  end

  # Below the collector's reserved bounds, so admission measures each frame exactly.
  @tag limits: %{event_bytes: 450}
  test "event byte limit is applied before buffering", c do
    assert :ok = stage(c.a, "start", 1)
    assert {:error, :oversize} = stage(c.a, "point", 2)
    assert :ets.info(:sys.get_state(c.server).ingress.slots, :size) <= 1
    assert :ok = stage(c.a, "stop", 3)
    assert %{observations: [%{coverage: %{dropped: 1}}], losses: losses} = list(c.a)
    assert losses == %{oversize: 1}
  end

  @tag limits: %{account_events_per_second: 1, node_events_per_second: 2}
  test "source admission is bounded independently per tenant and across the node", c do
    assert :ok = stage(c.a, "start", 1)
    assert {:error, :rate_limit} = stage(c.a, "stop", 3)
    assert :ok = stage(c.b, "start", 1)
    :atomics.put(c.time, 1, 1_000_000)
    assert :ok = stage(c.a, "stop", 3)
    assert [%{coverage: %{dropped: 1}}] = list(c.a).observations
    assert list(c.b).losses == %{}
  end

  @tag capacity: 2
  test "lease death purges every tenant's queued and committed rows", c do
    capture(c.a)
    capture(c.b)
    :sys.suspend(c.server)

    try do
      assert :ok = stage(c.a, "point", 4)
      assert :ok = stage(c.b, "point", 6)
      GenServer.stop(c.a.lease)
      assert {:error, :unbound} = stage(c.a, "point", 5)
    after
      :sys.resume(c.server)
    end

    for tenant <- [c.a, c.b],
        do: assert({:error, :not_found} = EventBuffer.list(c.server, tenant.list))

    state = :sys.get_state(c.server)
    assert %{rings: rings, count: 0, bytes: 0, roots: 0} = state
    assert rings == %{}

    for table <- EventBuffer.source(c.server).tables, do: assert(:ets.info(table, :size) == 0)
    assert {:error, :unbound} = EventBuffer.bind(c.server, c.a.context.account_id)
  end

  test "an unresolved renewal defers the tenant's queued rows without revoking its binding", c do
    :sys.suspend(c.server)

    try do
      assert :ok = stage(c.a, "start", 1)
      assert :ok = stage(c.a, "point", 2)

      :sys.replace_state(c.a.lease, fn lease ->
        :ets.insert(lease.watch, {:start, 0, 4_000})
        lease
      end)

      :atomics.put(c.time, 2, 5_001)
    after
      :sys.resume(c.server)
    end

    assert {:error, :unbound} = stage(c.a, "stop", 3)
    assert {:error, :not_found} = EventBuffer.list(c.server, nil)
    assert %{count: 0, ingress: %{slots: slots}} = :sys.get_state(c.server)
    assert :ets.info(slots, :size) == 2

    :sys.replace_state(c.a.lease, fn lease ->
      :ets.insert(lease.watch, {:start, 4_000, nil})
      %{lease | start: 4_000}
    end)

    assert :ok = stage(c.a, "stop", 4)
    assert %{observations: [cut], losses: losses} = list(c.a)
    assert losses == %{}

    assert {:ok, %{events: [_, %{"kind" => "db.query"}, _]}} =
             EventBuffer.get(c.server, c.a.get, cut.observation_id)
  end

  test "a delayed lease timer cannot authorize a read or a commit", c do
    [cut] = capture(c.a).observations
    :atomics.put(c.time, 2, 5000)

    assert {:error, :unbound} = stage(c.a, "stop", 4)

    assert {:error, :not_found} = EventBuffer.get(c.server, c.a.get, cut.observation_id)
    # Expiry is final, even if the clock says otherwise.
    :atomics.put(c.time, 2, 0)
    for tenant <- [c.a, c.b], do: assert({:error, :unbound} = stage(tenant, "start", 5))
  end

  test "new seals cannot enter a list traversal even with identical timestamps", c do
    capture(c.a)
    second = %{c.a | context: %{c.a.context | root_id: handle("root_", 2)}}
    assert :ok = stage(second, "start", 4)
    assert :ok = stage(second, "stop", 5)
    assert %{observations: [first], next: next} = list(c.a, %{limit: 1})
    third = %{c.a | context: %{c.a.context | root_id: handle("root_", 3)}}
    assert :ok = stage(third, "start", 6)
    assert :ok = stage(third, "stop", 7)
    assert %{observations: [last], next: nil} = list(c.a, next)
    refute last.root_id in [first.root_id, third.context.root_id]
    assert list(c.a, %{action: "other"}).observations == []
    assert length(list(c.a, %{action: "orders.save"}).observations) == 3
    assert {:error, :invalid_request} = EventBuffer.list(c.server, c.a.list, %{limit: 26})
  end

  test "a new epoch invalidates stale producer handles and all old cuts", c do
    [cut] = capture(c.a).observations
    stop_supervised!(EventBuffer)
    server = start_supervised!({EventBuffer, c.opts})
    assert {:ok, binding} = EventBuffer.bind(server, c.a.context.account_id)
    refute binding.epoch == c.a.binding.epoch
    assert {:error, :unbound} = stage(c.a, "start", 1)
    assert {:error, :not_found} = EventBuffer.get(server, c.a.get, cut.observation_id)
  end

  @tag limits: %{node_bytes: 1024}
  test "node byte pressure rejects new data without spending existing evidence", c do
    page = capture(c.a)
    assert [_] = page.observations
    assert %{observations: [], losses: %{capacity: 1}} = capture(c.b)
    assert page == list(c.a)
  end

  @tag limits: %{account_bytes: 600}
  test "bytes evict oldest in the tenant and preserve evidence of loss", c do
    assert %{observations: [%{coverage: %{evicted: 1}} = cut], losses: %{eviction: 1}} =
             capture(c.a)

    assert {:ok, %{events: [%{"phase" => "stop", "seq" => "2"}]}} =
             EventBuffer.get(c.server, c.a.get, cut.observation_id)
  end

  @tag limits: %{node_events_per_second: 8}
  test "concurrent emitters never exceed the node budget", c do
    outcomes =
      1..48
      |> Task.async_stream(
        fn n ->
          tenant = if rem(n, 2) == 0, do: c.a, else: c.b
          stage(tenant, "start", n)
        end,
        max_concurrency: 12
      )
      |> Enum.frequencies()

    assert outcomes[{:ok, :ok}] == 8
    assert outcomes[{:ok, {:error, :rate_limit}}] == 40
    assert list(c.a).losses.rate_limit + list(c.b).losses.rate_limit == 40
  end

  test "only confirmed children commit once, dropped sources are attributed", c do
    a = c.a
    start = put_elem(input("start"), 3, handle("ev_", 1))
    assert :ok = Fixtures.record(a.binding, frame(a, 1), start)
    assert :ok = Fixtures.record(a.binding, frame(a, 2), start)
    assert :ok = stage(a, "point", 3)
    assert :ok = charge(a.binding, :handler_down)
    assert :ok = Fixtures.record(a.binding, frame(a, 4, handle("sp_", 7)), input("point"))
    assert :ok = stage(a, "stop", 5)

    assert %{observations: [cut], losses: %{handler_down: 1, unconfirmed: 1, duplicate: 1}} =
             list(a)

    assert cut.coverage.dropped == 3

    assert {:ok, %{events: [first, db, last]}} =
             EventBuffer.get(c.server, a.get, cut.observation_id)

    refute first["emitter_id"] == handle("em_", 1)
    assert first["emitter_id"] == last["emitter_id"]
    assert first["event_id"] == handle("ev_", 1)
    assert db["kind"] == "db.query"
  end

  test "expiry during admission fences even a still-running lease process", c do
    state = :sys.get_state(c.server)
    parent = self()

    # The gate runs after the first lease check and before the row is inserted.
    active? = fn ->
      send(parent, :admitting)

      receive do
        :resume -> true
      end
    end

    producer =
      Task.async(fn ->
        Fixtures.record(c.a.binding, frame(c.a, 1), input("start"), active?: active?)
      end)

    assert_receive :admitting
    :sys.suspend(c.a.lease)

    try do
      :atomics.put(c.time, 2, 5_000)
      assert {:error, :not_found} = EventBuffer.list(c.server, c.a.list)
      assert Process.alive?(c.a.lease)
      send(producer.pid, :resume)
      assert {:error, :unbound} = Task.await(producer)
      assert :ets.info(state.ingress.slots, :size) == 0
    after
      :sys.resume(c.a.lease)
    end
  end

  test "a collector query keeps only counts, never its SQL, parameters or repo", c do
    for {phase, n} <- [{"start", 1}, {"point", 2}, {"stop", 3}],
        do: assert(:ok = stage(c.a, phase, n))

    assert [%{coverage: %{equality: :disabled}} = cut] = list(c.a).observations
    assert {:ok, %{events: [_, db, _]}} = EventBuffer.get(c.server, c.a.get, cut.observation_id)
    assert db["attrs"] == %{"operation" => "SELECT", "result" => "ok", "query_us" => 10_000}
    assert db["duration_us"] == 12_000
    state = :sys.get_state(c.server)
    refute :erlang.term_to_binary(state.rings) =~ @secret
    refute :erlang.term_to_binary(state.rings) =~ "GoodBase.Repo"
  end
end
