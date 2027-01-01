defmodule GoodBase.Runtime.Production.AccountsTest do
  @moduledoc "Which accounts a node records, from telemetry in to history out."
  use ExUnit.Case, async: false

  alias GoodBase.Accounts.{Account, AccountUser, Scope, User}
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Collector, EventBuffer, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.EventBuffer.Admission
  alias Phoenix.LiveView.Socket

  @second 1_000_000
  @action %{{"GoodBase.Runtime.Production.AccountsTest", "save"} => "orders.save"}
  # A history window and the life of a page cursor.
  @idle 121 * @second

  setup tags do
    {scenario, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)
    listed = Ecto.UUID.generate()

    # The capture shorthand stands in for the rules, beside the same alias.
    triggers =
      if tags[:capture],
        do: %{capture: %{"members.add" => [exceptions: true]}},
        else: %{rules: []}

    settings = Map.put(triggers, :aliases, @action)

    accounts =
      if tags[:list],
        do: [accounts: [Map.put(settings, :id, listed)]],
        else: [accounts: :all] ++ Map.to_list(settings)

    {:ok, policy} =
      Policy.parse([enabled: true, deployment: "shop-prod", policy_version: 7] ++ accounts)

    pin = Policy.pin(policy)
    time = :atomics.new(2, [])
    source = :ets.new(:source, [:public])
    :ets.insert(source, pin: pin, ledger: :ok, inactive: [])

    sources = %{
      pin: fn -> :ets.lookup_element(source, :pin, 2) end,
      ledger_ready: fn -> :ets.lookup_element(source, :ledger, 2) end,
      inactive: fn -> :ets.lookup_element(source, :inactive, 2) end
    }

    # A hook set by a test runs once in the producer, between its lookup and its first use.
    lease_clock = fn ->
      (Process.delete(:interleave) || fn -> :ok end).()
      :atomics.get(time, 2)
    end

    lease = start_supervised!({Lease, policy: policy, sources: sources, clock: lease_clock})
    opts = [policy: policy, runtime_id: scenario.trigger.runtime_id]
    clock = fn -> :atomics.get(time, 1) end
    now = scenario.now

    buffer =
      start_supervised!(
        {EventBuffer, [lease: lease, grace_ms: 0, clock: clock, utc: fn -> now end] ++ opts}
      )

    collector = start_supervised!({Collector, [buffer: buffer] ++ opts})

    %{
      policy: policy,
      pin: pin,
      lease: lease,
      buffer: buffer,
      collector: collector,
      time: time,
      source: source,
      principal: hd(scenario.principals),
      now: now,
      runtime: opts[:runtime_id],
      listed: listed
    }
  end

  defp callback(account) do
    account = %Account{id: account, status: :active}
    user = %User{id: Ecto.UUID.generate(), confirmed_at: ~N[2026-01-01 00:00:00]}
    member = %AccountUser{id: Ecto.UUID.generate(), user_id: user.id, account_id: account.id}
    scope = %Scope{account: account, user: user, account_user: member}

    socket = %Socket{
      root_pid: self(),
      transport_pid: self(),
      view: __MODULE__,
      assigns: %{current_account: account, current_scope: scope}
    }

    %{socket: socket, event: "save", telemetry_span_context: make_ref()}
  end

  defp emit(phase, meta) do
    event = [:phoenix, :live_view, :handle_event, phase]

    for %{id: Collector} = handler <- :telemetry.list_handlers(event),
        do: assert(:ok = handler.function.(event, %{duration: 1}, meta, handler.config))
  end

  defp save(account) do
    meta = callback(account)
    emit(:start, meta)
    emit(:stop, meta)
  end

  defp read(c, account, opts \\ %{}) do
    principal = %{c.principal | account_id: account}

    request =
      TenantGrant.bind(
        %{
          deployment: c.pin.deployment,
          operation: :observations,
          reason: :investigation,
          runtime_id: c.runtime
        },
        principal
      )

    {:ok, grant} = TenantGrant.read(c.policy, c.pin, request, principal, c.now)
    EventBuffer.list(c.buffer, grant, opts)
  end

  defp page(c, account) do
    assert {:ok, page} = read(c, account)
    page
  end

  defp all(c, account, opts \\ %{limit: 25}) do
    assert {:ok, %{observations: rows, next: next}} = read(c, account, opts)
    if next, do: rows ++ all(c, account, Map.put(next, :limit, 25)), else: rows
  end

  defp bound(c) do
    %{bindings: table} = EventBuffer.source(c.buffer)
    for [id] <- :ets.match(table, {:"$1", :_, :_}), is_binary(id), do: id
  end

  # Two passes of the writer, so that one started after the clock moved has finished.
  defp pass(c, at) do
    :atomics.put(c.time, 1, at)
    for _ <- 1..2, do: await_pass(c.buffer)
  end

  defp await_pass(buffer) do
    :erlang.trace(buffer, true, [:receive])
    assert_receive {:trace, ^buffer, :receive, :drain}, 1_000
    :erlang.trace(buffer, false, [:receive])
    :sys.get_state(buffer)
  end

  defp renew(c, now) do
    owner = self()

    notify = fn state, event, _ ->
      send(owner, event)
      state
    end

    :ok = :sys.install(c.lease, {notify, nil})
    :atomics.put(c.time, 2, now)
    send(c.lease, :renew)
    assert_receive {:noreply, %{start: ^now, task: nil}}, 1_000
    :ok = :sys.remove(c.lease, notify)
  end

  test "an account is recorded from its first event, without being named or bound before", c do
    [a, b, quiet] = for _ <- 1..3, do: Ecto.UUID.generate()
    assert bound(c) == []
    save(a)
    save(b)
    save(b)

    assert %{observations: [%{action: "orders.save", terminal: %{phase: "stop"}} = first]} =
             page = page(c, a)

    assert page.losses == %{}
    assert %{observations: [_, _] = others} = page(c, b)
    refute first.observation_id in Enum.map(others, & &1.observation_id)
    assert Enum.sort(bound(c)) == Enum.sort([a, b])

    # Reading an account that did nothing neither fails nor binds it.
    assert %{observations: [], losses: losses} = page(c, quiet)
    assert losses == %{}
    refute quiet in bound(c)
  end

  @tag :list
  test "an account outside the list is never recorded", c do
    save(Ecto.UUID.generate())
    assert bound(c) == []
    save(c.listed)
    assert bound(c) == [c.listed]
    assert %{observations: [_]} = page(c, c.listed)
  end

  @tag :capture
  test "with capture beside accounts: :all, any account is recorded from its first event", c do
    assert [{:all, %{rules: [%{id: "exception.members.add"}]}}] = Policy.settings(c.policy)
    [a, quiet] = for _ <- 1..2, do: Ecto.UUID.generate()
    save(a)
    assert %{observations: [%{action: "orders.save"}]} = page(c, a)
    assert %{observations: []} = page(c, quiet)
    assert bound(c) == [a]
  end

  @tag :capture
  @tag :list
  test "with capture in a listed account's settings, only that account is recorded", c do
    assert [{_, %{rules: [%{id: "exception.members.add"}]}}] = Policy.settings(c.policy)
    save(Ecto.UUID.generate())
    assert bound(c) == []
    save(c.listed)
    assert bound(c) == [c.listed]
    assert %{observations: [%{action: "orders.save"}]} = page(c, c.listed)
  end

  test "a malformed account ID binds nothing", c do
    save(String.upcase(Ecto.UUID.generate()))
    save("*")
    assert bound(c) == []
  end

  test "a suspended account stops at the next renewal and resumes once active", c do
    [a, b] = for _ <- 1..2, do: Ecto.UUID.generate()
    save(a)
    assert %{observations: [before]} = page(c, a)

    # The socket still says active. Rows staged before the renewal are discarded.
    :ets.insert(c.source, {:inactive, [a]})
    :sys.suspend(c.buffer)
    save(a)
    renew(c, 2_000)
    :sys.resume(c.buffer)
    assert {:error, :not_found} = read(c, a)
    save(a)
    save(b)
    assert %{observations: [_]} = page(c, b)

    new = Ecto.UUID.generate()
    :ets.insert(c.source, {:inactive, [a, new]})
    renew(c, 4_000)
    save(new)
    refute new in bound(c)

    :ets.insert(c.source, {:inactive, []})
    renew(c, 6_000)
    save(a)
    save(new)
    assert %{observations: [_, ^before], losses: losses} = page(c, a)
    assert losses == %{context_lost: 2}
    assert %{observations: [_]} = page(c, new)
  end

  test "a suspension that no renewal could see stops with the lease", c do
    a = Ecto.UUID.generate()
    save(a)
    :ets.insert(c.source, inactive: [a], ledger: {:error, :audit_unavailable})
    ref = Process.monitor(c.lease)
    send(c.lease, :renew)
    :atomics.put(c.time, 2, 4_999)
    assert %{observations: [_]} = page(c, a)

    # The outage outlasts the lease, so every account stops, not only this one.
    :atomics.put(c.time, 2, 5_000)
    b = Ecto.UUID.generate()
    save(b)
    assert {:error, :not_found} = read(c, a)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1_000
    assert {:error, :not_found} = read(c, b)
    assert %{mode: :detached} = Collector.status()
    assert bound(c) == []
  end

  test "disabling the pin stops every account at the next renewal", c do
    [a, b] = for _ <- 1..2, do: Ecto.UUID.generate()
    save(a)
    ref = Process.monitor(c.lease)
    :ets.insert(c.source, {:pin, %{c.pin | enabled: false}})
    send(c.lease, :renew)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 1_000
    assert %{mode: :detached} = Collector.status()
    save(b)
    for account <- [a, b], do: assert({:error, :not_found} = read(c, account))
    assert bound(c) == []
  end

  test "an idle account is forgotten with its history, and its next event binds it again", c do
    [a, b] = for _ <- 1..2, do: Ecto.UUID.generate()
    save(a)
    assert %{observations: [_]} = page(c, a)
    pass(c, 62 * @second)
    save(b)
    assert %{observations: [], losses: %{expired: 2}} = page(c, a)

    pass(c, @idle - 1)
    assert a in bound(c)
    pass(c, @idle)
    assert bound(c) == [b]
    assert %{observations: [_]} = page(c, b)
    assert map_size(:sys.get_state(c.buffer).rings) == 1

    save(a)
    assert %{observations: [_], losses: losses} = page(c, a)
    assert losses == %{}
  end

  test "a loss keeps its binding for a whole window, and node totals outlive it", c do
    a = Ecto.UUID.generate()
    save(a)
    pass(c, 100 * @second)
    %{bindings: table} = EventBuffer.source(c.buffer)
    assert :ok = Admission.charge(Admission.lookup(table, a), :overload)

    pass(c, 220 * @second)
    assert %{losses: %{overload: 1}} = page(c, a)
    pass(c, 221 * @second)
    assert bound(c) == []
    assert %{losses: losses} = page(c, a)
    assert losses == %{}
    assert %{rejected_roots: %{overload: 1}} = Collector.status()
  end

  test "an event that finds its binding evicted binds again and is recorded", c do
    a = Ecto.UUID.generate()
    save(a)
    pass(c, 0)
    Process.put(:interleave, fn -> pass(c, @idle) end)
    save(a)
    refute Process.get(:interleave)
    assert %{observations: [_], losses: losses} = page(c, a)
    assert losses == %{}
  end

  test "a callback that outlives its account's binding is counted as lost", c do
    a = Ecto.UUID.generate()
    meta = callback(a)
    emit(:start, meta)
    pass(c, 0)
    pass(c, @idle)
    assert bound(c) == []
    emit(:stop, meta)
    assert %{observations: [], losses: losses} = page(c, a)
    assert losses == %{context_lost: 1}
  end

  test "an account bound after an outage of the handlers reports the gap for one window", c do
    [a, b, later] = for _ <- 1..3, do: Ecto.UUID.generate()
    save(a)
    :ok = :telemetry.detach(Collector)
    send(c.collector, :check)
    :sys.get_state(c.collector)
    save(b)
    for account <- [a, b, later], do: assert(%{losses: %{handler_down: 1}} = page(c, account))
    pass(c, 60 * @second)
    assert %{losses: losses} = page(c, later)
    assert losses == %{}
  end

  test "a first event that loses the race to bind uses the winner's binding", c do
    a = Ecto.UUID.generate()
    Process.put(:interleave, fn -> fn -> save(a) end |> Task.async() |> Task.await() end)
    save(a)
    refute Process.get(:interleave)
    assert %{observations: [_, _], losses: losses} = page(c, a)
    assert losses == %{}
    assert map_size(:sys.get_state(c.buffer).rings) == 1
  end

  test "concurrent first events share one binding and lose nothing", c do
    accounts = for _ <- 1..20, do: Ecto.UUID.generate()
    parent = self()

    tasks =
      for account <- accounts, _ <- 1..10 do
        Task.async(fn ->
          send(parent, :ready)
          receive(do: (:go -> save(account)))
        end)
      end

    for _ <- tasks, do: assert_receive(:ready)
    for task <- tasks, do: send(task.pid, :go)
    Task.await_many(tasks)
    # One pass or read drains at most 128 staged events.
    for _ <- 1..4, do: await_pass(c.buffer)
    assert :ets.info(EventBuffer.source(c.buffer).slots, :size) == 0

    for account <- accounts do
      assert length(all(c, account)) == 10
      assert page(c, account).losses == %{}
    end

    assert Enum.sort(bound(c)) == Enum.sort(accounts)
    assert map_size(:sys.get_state(c.buffer).rings) == 20
  end
end
