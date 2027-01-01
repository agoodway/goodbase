defmodule GoodBase.Runtime.Production.Access.LeaseTest do
  use ExUnit.Case, async: true

  alias GoodBase.Accounts.Account
  alias GoodBase.Runtime.Production.Access.{Collection, Lease}
  alias GoodBase.Runtime.Production.Policy

  setup do
    {scenario, []} =
      Code.eval_file("../../../../fixtures/production/scenario_helper.exs", __DIR__)

    {:ok, policy} = Policy.parse(scenario.policy)
    pin = Policy.pin(policy)
    id = scenario.trigger.account_id

    sources = %{
      pin: fn -> pin end,
      account: fn account -> %Account{id: account, status: :active} end,
      ledger_ready: fn -> :ok end,
      inactive: fn -> [] end
    }

    opts = [policy: policy, sources: sources]
    %{opts: opts, id: id, pin: pin, policy: policy, sources: sources, scenario: scenario}
  end

  test "no initial agreement means no collection or system capture", c do
    for override <- [
          %{pin: fn -> nil end},
          %{pin: fn -> %{c.pin | enabled: false} end},
          %{pin: fn -> %{c.pin | digest: "other"} end},
          %{pin: fn -> raise "offline" end},
          %{ledger_ready: fn -> {:error, :down} end},
          %{ledger_ready: fn -> exit(:offline) end}
        ] do
      sources = Map.merge(c.sources, override)
      assert {:error, :forbidden} = Collection.capture(c.policy, c.scenario.trigger, sources)
      assert {:error, _} = start_supervised({Lease, Keyword.put(c.opts, :sources, sources)})
    end

    for account <- [
          fn _ -> nil end,
          fn _ -> %Account{id: c.id, status: :suspended} end,
          fn _ -> %Account{id: hd(c.scenario.principals).account_id} end
        ] do
      sources = %{c.sources | account: account}
      assert {:error, :forbidden} = Collection.capture(c.policy, c.scenario.trigger, sources)
    end

    for inactive <- [fn -> raise "offline" end, fn -> nil end] do
      sources = %{c.sources | inactive: inactive}
      assert {:error, _} = start_supervised({Lease, Keyword.put(c.opts, :sources, sources)})
    end
  end

  test "tenant, generation and monotonic cutoff are exact, and expiry is final", c do
    time = :atomics.new(1, [])

    lease =
      start_supervised!({Lease, Keyword.put(c.opts, :clock, fn -> :atomics.get(time, 1) end)})

    ref = Process.monitor(lease)
    refute Lease.valid?(lease, c.pin, Ecto.UUID.generate())
    refute Lease.valid?(lease, %{c.pin | generation: 8})
    refute Lease.valid?(lease, %{c.pin | generation: 8}, c.id)
    :atomics.put(time, 1, 4_999)
    assert Lease.valid?(lease, c.pin, c.id)
    :atomics.put(time, 1, 5_000)
    refute Lease.valid?(lease, c.pin, c.id)
    assert_receive {:DOWN, ^ref, :process, ^lease, :normal}
    :atomics.put(time, 1, 0)
    refute Lease.valid?(lease, c.pin, c.id)
  end

  test "a watch expires even while the lease mailbox is suspended", c do
    time = :atomics.new(1, [])

    lease =
      start_supervised!({Lease, Keyword.put(c.opts, :clock, fn -> :atomics.get(time, 1) end)})

    assert :error = Lease.watch(lease, %{c.pin | generation: 8})
    assert {:ok, watch} = Lease.watch(lease, c.pin)
    :sys.suspend(lease)

    try do
      :atomics.put(time, 1, 4_999)
      assert Lease.current?(watch)
      :atomics.put(time, 1, 5_000)
      refute Lease.current?(watch)
    after
      :sys.resume(lease)
    end

    stop_supervised!(Lease)
    :atomics.put(time, 1, 0)
    refute Lease.current?(watch)
  end

  test "a watch taken before renewal follows the renewed deadline, then expires", c do
    owner = self()
    time = :atomics.new(1, [])

    lease =
      start_supervised!({Lease, Keyword.put(c.opts, :clock, fn -> :atomics.get(time, 1) end)})

    ref = Process.monitor(lease)
    assert {:ok, watch} = Lease.watch(lease, c.pin)

    notify = fn state, event, _ ->
      send(owner, event)
      state
    end

    :ok = :sys.install(lease, {notify, nil})
    :atomics.put(time, 1, 4_000)
    send(lease, :renew)
    assert_receive {:noreply, %{start: 4_000, task: nil}}, 1_000

    for now <- [5_000, 8_999] do
      :atomics.put(time, 1, now)
      assert Lease.current?(watch)
    end

    :atomics.put(time, 1, 9_000)
    refute Lease.current?(watch)
    refute Lease.valid?(lease, c.pin, c.id)
    assert_receive {:DOWN, ^ref, :process, ^lease, :normal}
    :atomics.put(time, 1, 5_000)
    refute Lease.current?(watch)
  end

  test "only the lease can extend its deadline", c do
    %{time: time, watch: {table, _} = watch} = gated(c)
    assert :ets.info(table, :protection) == :protected

    for row <- [{:start, 4_000, nil}, {:start, 0, 4_000}] do
      assert_raise ArgumentError, fn -> :ets.insert(table, row) end
    end

    assert_raise ArgumentError, fn -> :ets.delete(table, :start) end
    :atomics.put(time, 1, 5_000)
    refute Lease.current?(watch)
  end

  test "a start read before a valid renewal does not expire the renewed lease", c do
    %{lease: lease, time: time, watch: watch} = gated(c)

    # The observer has read start 0. Renew to 4_000 before its clock returns 5_000.
    Process.put(:during_clock, fn ->
      renew(lease, time, 4_000)
      :atomics.put(time, 1, 5_000)
    end)

    assert Lease.current?(watch)
    refute Process.get(:during_clock)
    assert Lease.valid?(lease, c.pin, c.id)
    :atomics.put(time, 1, 8_999)
    assert Lease.current?(watch)
    :atomics.put(time, 1, 9_000)
    refute Lease.current?(watch)
  end

  test "an observer rereads a renewal the lease confirmed in time but has not committed", c do
    %{lease: lease, time: time, gate: gate, watch: watch} = gated(c)
    hold_renewal(lease, time, gate)
    :atomics.put(time, 1, 5_000)

    # The first check sees the pending renewal. It commits during the second.
    Process.put(:during_clock, fn ->
      Process.put(:during_clock, fn ->
        :atomics.put(gate, 1, 0)
        send(lease, {:continue, 4_999})
        :sys.get_state(lease)
      end)
    end)

    assert Lease.current?(watch)
    refute Process.get(:during_clock)
    assert Lease.valid?(lease, c.pin, c.id)
  end

  test "a renewal that crosses the old deadline never authorizes and stops the lease", c do
    %{lease: lease, ref: ref, time: time, gate: gate, watch: watch} = gated(c)
    hold_renewal(lease, time, gate)

    # Start 4_000 is pending. It must not extend the old deadline.
    :atomics.put(time, 1, 4_999)
    assert Lease.current?(watch)
    :atomics.put(time, 1, 5_000)
    refute Lease.current?(watch)

    send(lease, {:continue, 5_000})
    assert_receive {:DOWN, ^ref, :process, ^lease, :normal}, 1_000
    refute Lease.current?(watch)
  end

  test "a renewal suspends an account before it can extend the deadline", c do
    inactive = :atomics.new(1, [])
    source = fn -> if :atomics.get(inactive, 1) == 1, do: [c.id], else: [] end
    opts = Keyword.put(c.opts, :sources, %{c.sources | inactive: source})
    %{lease: lease, time: time, gate: gate, watch: watch} = gated(%{c | opts: opts})
    assert Lease.current?(watch, c.id)
    :atomics.put(inactive, 1, 1)
    hold_renewal(lease, time, gate)

    # The lease has its answer but has not extended the deadline.
    assert Lease.status(watch, c.id) == :inactive
    assert Lease.current?(watch)
    :atomics.put(gate, 1, 0)
    send(lease, {:continue, 4_000})
    refute Lease.valid?(lease, c.pin, c.id)
    assert Lease.valid?(lease, c.pin)

    :atomics.put(inactive, 1, 0)
    renew(lease, time, 6_000)
    assert Lease.current?(watch, c.id)
    assert Lease.valid?(lease, c.pin, c.id)
  end

  test "an expiry observed before a renewal is published is final", c do
    %{lease: lease, ref: ref, time: time, gate: gate, watch: watch} = gated(c)
    :atomics.put(gate, 1, 1)
    send(lease, :renew)
    assert_receive {:clock, ^lease}, 1_000

    :atomics.put(time, 1, 5_000)
    refute Lease.current?(watch)
    send(lease, {:continue, 4_000})
    assert_receive {:clock, ^lease}, 1_000
    refute Lease.current?(watch)
    send(lease, {:continue, 5_000})
    assert_receive {:DOWN, ^ref, :process, ^lease, :normal}, 1_000
    refute Lease.current?(watch)
  end

  test "lease death between the start and clock reads is an expiry", c do
    %{lease: lease, ref: ref, time: time, watch: watch} = gated(c)

    Process.put(:during_clock, fn ->
      GenServer.stop(lease)
      assert_receive {:DOWN, ^ref, :process, ^lease, :normal}
      :atomics.put(time, 1, 5_000)
    end)

    refute Lease.current?(watch)
    :atomics.put(time, 1, 0)
    refute Lease.current?(watch)
  end

  # The test process runs :during_clock once, after its start read. While the
  # gate is up, each lease clock read waits for the test to supply its value.
  defp gated(c) do
    owner = self()
    time = :atomics.new(1, [])
    gate = :atomics.new(1, [])

    clock = fn ->
      cond do
        self() == owner ->
          (Process.delete(:during_clock) || fn -> :ok end).()
          :atomics.get(time, 1)

        :atomics.get(gate, 1) == 1 ->
          send(owner, {:clock, self()})

          receive do
            {:continue, now} -> now
          end

        true ->
          :atomics.get(time, 1)
      end
    end

    lease = start_supervised!({Lease, Keyword.put(c.opts, :clock, clock)})
    {:ok, watch} = Lease.watch(lease, c.pin)
    %{lease: lease, ref: Process.monitor(lease), time: time, gate: gate, watch: watch}
  end

  defp renew(lease, time, now) do
    owner = self()

    notify = fn state, event, _ ->
      send(owner, event)
      state
    end

    :ok = :sys.install(lease, {notify, nil})
    :atomics.put(time, 1, now)
    send(lease, :renew)
    assert_receive {:noreply, %{start: ^now, task: nil}}, 1_000
    :ok = :sys.remove(lease, notify)
  end

  # Leaves the lease reading its clock after publishing start 4_000 as pending.
  defp hold_renewal(lease, time, gate) do
    :atomics.put(time, 1, 4_000)
    :atomics.put(gate, 1, 1)
    send(lease, :renew)
    assert_receive {:clock, ^lease}, 1_000
    send(lease, {:continue, 4_000})
    assert_receive {:clock, ^lease}, 1_000
  end

  test "renewal checks both pin and ledger, then immediately invalidates on loss", c do
    for failure <- [:pin, :ledger_ready] do
      calls = :atomics.new(1, [])

      sources =
        Map.update!(c.sources, failure, fn check ->
          fn -> if :atomics.add_get(calls, 1, 1) == 1, do: check.(), else: :unavailable end
        end)

      lease = start_supervised!({Lease, Keyword.put(c.opts, :sources, sources)}, id: failure)
      ref = Process.monitor(lease)
      send(lease, :renew)
      assert_receive {:DOWN, ^ref, :process, ^lease, :normal}, 1_000
      refute Lease.valid?(lease, c.pin, c.id)
    end
  end

  test "a transient ledger outage retries within the original lease", c do
    owner = self()
    count = :atomics.new(1, [])

    sources = %{
      c.sources
      | ledger_ready: fn ->
          case :atomics.add_get(count, 1, 1) do
            2 ->
              {:error, :audit_unavailable}

            3 ->
              send(owner, :recovered)
              :ok

            _ ->
              :ok
          end
        end
    }

    lease = start_supervised!({Lease, Keyword.put(c.opts, :sources, sources)})
    send(lease, :renew)
    assert_receive :recovered, 1_000
    assert Lease.valid?(lease, c.pin, c.id)
  end

  test "automatic renewal extends agreement but a hung probe cannot outlive expiry", c do
    owner = self()
    count = :atomics.new(1, [])

    sources = %{
      c.sources
      | ledger_ready: fn ->
          case :atomics.add_get(count, 1, 1) do
            1 ->
              :ok

            2 ->
              send(owner, :renewed)
              :ok

            3 ->
              send(owner, {:blocked, self()})
              Process.sleep(:infinity)
          end
        end
    }

    lease = start_supervised!({Lease, Keyword.put(c.opts, :sources, sources)})
    ref = Process.monitor(lease)
    assert_receive :renewed, 3_000
    assert_receive {:blocked, worker}, 3_000
    worker_ref = Process.monitor(worker)
    assert Lease.valid?(lease, c.pin, c.id)
    refute_receive {:DOWN, ^ref, :process, ^lease, _}, 1_200
    assert_receive {:DOWN, ^ref, :process, ^lease, :normal}, 3_000
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}
  end
end
