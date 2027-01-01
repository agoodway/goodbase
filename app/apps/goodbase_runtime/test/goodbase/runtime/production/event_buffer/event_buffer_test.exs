defmodule GoodBase.Runtime.Production.EventBufferTest do
  use ExUnit.Case, async: true

  alias GoodBase.Accounts.Account
  alias GoodBase.Runtime.Observation.Event
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{EventBuffer, Policy, TenantGrant}

  @secret "secret-raw-input"
  @aliases %{{"Settings", "save"} => "orders.save"}

  setup tags do
    {scenario, []} =
      Code.eval_file("../../../../fixtures/production/scenario_helper.exs", __DIR__)

    {:ok, policy} =
      Policy.parse(Keyword.put(scenario.policy, :limits, Map.get(tags, :limits, %{})))

    pin = Policy.pin(policy)
    time = :atomics.new(2, [])
    runtime = scenario.trigger.runtime_id

    opts = [
      policy: policy,
      runtime_id: runtime,
      capacity: Map.get(tags, :capacity, 512),
      clock: fn -> :atomics.get(time, 1) end,
      grace_ms: Map.get(tags, :grace, 0),
      utc: fn -> DateTime.add(scenario.now, :atomics.get(time, 1), :microsecond) end
    ]

    server = start_supervised!({EventBuffer, opts})

    sources = %{
      pin: fn -> pin end,
      ledger_ready: fn -> :ok end,
      account: fn id -> %Account{id: id, status: :active} end
    }

    [a, b] =
      Enum.map(scenario.principals, fn p ->
        id = p.account_id

        lease =
          start_supervised!(
            {Lease,
             policy: policy,
             account_id: id,
             sources: sources,
             clock: fn -> :atomics.get(time, 2) end},
            id: id
          )

        {:ok, binding} = EventBuffer.bind(server, id, lease, @aliases)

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

  defp event(tenant, phase, n) do
    base = %{
      "kind" => "lv.event",
      "phase" => phase,
      "evidence" => "root",
      "at" => "2026-12-13T15:00:01.000000Z",
      "mono_us" => n,
      "span_id" => handle("sp_", 1),
      "event_id" => handle("ev_", n),
      "root_id" => tenant.context.root_id,
      "emitter_id" => handle("em_", 1),
      "emitter_seq" => Integer.to_string(n * 20),
      "attrs" => %{
        "view" => "Settings",
        "event" => "save",
        "connected" => true,
        "assigns" => @secret
      },
      "unknown" => @secret
    }

    case phase do
      "start" ->
        base

      "point" ->
        Map.merge(base, %{
          "kind" => "db.query",
          "evidence" => "scoped",
          "parent_span_id" => base["span_id"],
          "span_id" => handle("sp_", n),
          "duration_us" => 12_000,
          "attrs" => %{
            "operation" => "SELECT",
            "result" => "ok",
            "query_us" => 10_000,
            "sql" => @secret,
            "repo" => @secret
          }
        })

      _ ->
        Map.put(base, "duration_us", 940_000)
    end
  end

  defp stage(tenant, phase, n),
    do: EventBuffer.stage(tenant.binding, tenant.context, fn -> event(tenant, phase, n) end)

  defp list(tenant, opts \\ %{}) do
    assert {:ok, result} = EventBuffer.list(tenant.server, tenant.list, opts)
    result
  end

  defp capture(tenant) do
    assert :ok = stage(tenant, "start", 1)
    assert :ok = stage(tenant, "stop", 3)
    list(tenant)
  end

  test "only an exact current tenant binding may run even the projector", %{a: a, b: b} do
    assert {:error, :unbound} = EventBuffer.bind(a.server, a.context.account_id, b.lease)

    for context <- [
          nil,
          %{},
          b.context,
          Map.put(a.context, :extra, @secret),
          %{a.context | deployment: "wrong"},
          %{a.context | runtime_id: b.context.root_id},
          %{a.context | epoch: handle("ep_", 9)},
          %{a.context | root_id: @secret}
        ] do
      assert {:error, :unbound} =
               EventBuffer.stage(a.binding, context, fn -> send(self(), :ran) end)
    end

    refute_received :ran
    assert list(a).losses == %{}
    assert list(b).losses == %{}
  end

  test "untrusted projections, stale Events and projector failures never enter slots", %{a: a} do
    payload = event(a, "start", 1)
    row = %Event{epoch: a.binding.epoch, visibility: :public, payload: payload, bytes: 1}

    for bad <- [
          %{row | epoch: handle("ep_", 7)},
          %{row | visibility: {:trace, @secret}},
          Map.put(payload, "phase", @secret),
          Map.put(payload, "kind", "beam.call"),
          Map.put(payload, "root_id", handle("root_", 3)),
          put_in(payload, ["attrs", "connected"], false)
        ] do
      assert {:error, :projection} = EventBuffer.stage(a.binding, a.context, fn -> bad end)
    end

    assert {:error, :projection} =
             EventBuffer.stage(a.binding, a.context, fn -> raise @secret end)

    assert %{observations: [], losses: %{projection: 7}} = list(a)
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

  @tag limits: %{event_bytes: 50}
  test "event byte limit is applied before buffering", c do
    assert {:error, :oversize} = stage(c.a, "start", 1)
    assert list(c.a).losses == %{oversize: 1}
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

  @tag limits: %{node_roots: 2, node_events: 4}, capacity: 2
  test "lease death purges queued and committed rows without invalidating the other tenant", c do
    capture(c.a)
    other = capture(c.b)
    :sys.suspend(c.server)

    try do
      assert :ok = stage(c.a, "point", 4)
      assert :ok = stage(c.a, "point", 6)
      GenServer.stop(c.a.lease)
      assert {:error, :unbound} = stage(c.a, "point", 5)
    after
      :sys.resume(c.server)
    end

    assert {:error, :not_found} = EventBuffer.list(c.server, c.a.list)
    assert list(c.b) == other

    second = %{c.b | context: %{c.b.context | root_id: handle("root_", 2)}}
    assert :ok = stage(second, "start", 4)
    assert :ok = stage(second, "stop", 5)
    assert %{observations: [_, _], losses: %{}} = list(c.b)
  end

  @tag limits: %{node_roots: 1, node_events: 2, node_bytes: 1024}
  test "a delayed lease timer cannot authorize a read or a commit", c do
    [cut] = capture(c.a).observations
    :atomics.put(c.time, 2, 5000)
    assert {:error, :not_found} = EventBuffer.get(c.server, c.a.get, cut.observation_id)
    assert {:error, :unbound} = stage(c.a, "start", 5)
    :atomics.put(c.time, 2, 0)
    assert %{observations: [_], losses: %{}} = capture(c.b)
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
    assert {:ok, binding} = EventBuffer.bind(server, c.a.context.account_id, c.a.lease)
    refute binding.epoch == c.a.binding.epoch
    assert {:error, :unbound} = stage(c.a, "start", 1)
    assert {:error, :unbound} = EventBuffer.stage(binding, c.a.context, fn -> raise @secret end)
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
    assert :ok = stage(a, "start", 1)
    assert :ok = stage(a, "point", 2)
    assert :ok = stage(a, "point", 2)
    assert :ok = EventBuffer.record_loss(a.binding, a.context, :handler_down)

    assert :ok =
             EventBuffer.stage(a.binding, a.context, fn ->
               Map.put(event(a, "point", 3), "parent_span_id", handle("sp_", 7))
             end)

    assert :ok = stage(a, "stop", 4)

    assert %{observations: [cut], losses: %{handler_down: 1, unconfirmed: 1, duplicate: 1}} =
             list(a)

    assert cut.coverage.dropped == 3

    assert {:ok, %{events: [first, db, last]}} =
             EventBuffer.get(c.server, a.get, cut.observation_id)

    refute first["emitter_id"] == handle("em_", 1)
    assert first["emitter_id"] == last["emitter_id"]
    assert db["event_id"] == handle("ev_", 2)
  end

  test "revocation during projection fences even a still-running lease process", c do
    state = :sys.get_state(c.server)
    parent = self()

    producer =
      Task.async(fn ->
        EventBuffer.stage(c.a.binding, c.a.context, fn ->
          send(parent, :projecting)

          receive do
            :resume -> event(c.a, "start", 1)
          end
        end)
      end)

    assert_receive :projecting
    :sys.suspend(c.a.lease)

    try do
      assert {:error, :not_found} = EventBuffer.list(c.server, c.a.list)
      assert Process.alive?(c.a.lease)
      send(producer.pid, :resume)
      assert {:error, :unbound} = Task.await(producer)
      assert :ets.info(state.ingress.slots, :size) == 0
    after
      :sys.resume(c.a.lease)
    end
  end

  test "counts-only projection rebuilds Event wrappers and discards private equality", c do
    assert :ok = stage(c.a, "start", 1)

    query =
      event(c.a, "point", 2)
      |> Map.delete("unknown")
      |> update_in(["attrs"], &Map.drop(&1, ~w(sql repo)))

    key = :crypto.strong_rand_bytes(32)
    {:ok, row} = Event.stage(c.a.binding.epoch, query, %{}, {:epoch_hmac, key})
    assert :ok = EventBuffer.stage(c.a.binding, c.a.context, fn -> row end)
    assert :ok = stage(c.a, "stop", 3)
    assert [%{coverage: %{equality: :disabled}}] = list(c.a).observations
    state = :sys.get_state(c.server)
    refute :erlang.term_to_binary(state.rings) =~ key
    refute :erlang.term_to_binary(state.rings) =~ @secret
  end
end
