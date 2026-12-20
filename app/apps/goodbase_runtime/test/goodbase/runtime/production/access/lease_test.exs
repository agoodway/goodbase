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
      ledger_ready: fn -> :ok end
    }

    opts = [policy: policy, account_id: id, sources: sources]
    %{opts: opts, id: id, pin: pin, policy: policy, sources: sources, scenario: scenario}
  end

  test "no initial agreement means no collection or system capture", c do
    for override <- [
          %{pin: fn -> nil end},
          %{pin: fn -> %{c.pin | enabled: false} end},
          %{pin: fn -> %{c.pin | digest: "other"} end},
          %{pin: fn -> raise "offline" end},
          %{ledger_ready: fn -> {:error, :down} end},
          %{ledger_ready: fn -> exit(:offline) end},
          %{account: fn _ -> nil end},
          %{account: fn _ -> %Account{id: c.id, status: :suspended} end},
          %{account: fn _ -> %Account{id: hd(c.scenario.principals).account_id} end}
        ] do
      sources = Map.merge(c.sources, override)
      assert {:error, :forbidden} = Collection.capture(c.policy, c.scenario.trigger, sources)
      assert {:error, _} = start_supervised({Lease, Keyword.put(c.opts, :sources, sources)})
    end
  end

  test "tenant, generation and monotonic cutoff are exact, and expiry is final", c do
    time = :atomics.new(1, [])

    lease =
      start_supervised!({Lease, Keyword.put(c.opts, :clock, fn -> :atomics.get(time, 1) end)})

    ref = Process.monitor(lease)
    refute Lease.valid?(lease, c.pin, hd(c.scenario.principals).account_id)
    refute Lease.valid?(lease, %{c.pin | generation: 8}, c.id)
    :atomics.put(time, 1, 4_999)
    assert Lease.valid?(lease, c.pin, c.id)
    :atomics.put(time, 1, 5_000)
    refute Lease.valid?(lease, c.pin, c.id)
    assert_receive {:DOWN, ^ref, :process, ^lease, :normal}
    :atomics.put(time, 1, 0)
    refute Lease.valid?(lease, c.pin, c.id)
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
