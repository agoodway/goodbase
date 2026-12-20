defmodule GoodBase.Runtime.Production.OperatorTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.Account
  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Audit, Operator, Policy}
  alias GoodBase.Runtime.Production.Directory.Storage
  alias GoodBase.Runtime.Production.Storage.AccessEvent

  setup tags do
    unless tags[:race] do
      owner = Sandbox.start_owner!(Repo, shared: true)
      on_exit(fn -> Sandbox.stop_owner(owner) end)
    end

    id = Ecto.UUID.generate()
    deployment = "operator-" <> Ecto.UUID.generate()

    options = [
      enabled: true,
      deployment: deployment,
      policy_version: 7,
      accounts: [%{id: id, readers: [], rules: []}]
    ]

    %{options: options, deployment: deployment, id: id}
  end

  test "only a validated policy can provision, and the exact pin is the retry key", c do
    assert {:error, :invalid_policy} = Operator.provision([enabled: false], :absent)

    assert {:error, :invalid_policy} =
             Operator.provision([secret: "canary"] ++ c.options, :absent)

    assert {:error, :invalid_generation} = Operator.provision(c.options, 0)
    assert {:error, :invalid_generation} = Operator.disable(c.deployment, 7.0)
    assert {:error, :conflict} = Operator.provision(c.options, 6)
    assert {:error, :conflict} = Operator.disable(c.deployment, 7)
    assert Storage.pin(c.deployment) == :error
    assert events(c) == []

    assert {:ok, :applied} = Operator.provision(c.options, :absent)
    assert {:ok, :unchanged} = Operator.provision(c.options, :absent)
    changed = Keyword.put(c.options, :limits, %{history_seconds: 5})
    assert {:error, :conflict} = Operator.provision(changed, :absent)
    assert {:error, :conflict} = Operator.provision(changed, 6)
    assert Storage.pin(c.deployment) == pin(c.options)
    assert events(c) == [{:policy_activated, 7}]
  end

  test "disable preserves the tombstone and even rollback requires a higher generation", c do
    assert {:ok, :applied} = Operator.provision(c.options, :absent)
    assert {:error, :conflict} = Operator.disable(c.deployment, 6)
    assert {:error, :conflict} = Operator.disable("other", 7)
    assert {:ok, :applied} = Operator.disable(c.deployment, 7)
    assert {:ok, :unchanged} = Operator.disable(c.deployment, 7)
    assert {:error, :conflict} = Operator.provision(c.options, :absent)
    assert {:error, :conflict} = Operator.provision(c.options, 6)
    assert {:error, :invalid_generation} = Operator.provision(c.options, 7)
    assert Storage.pin(c.deployment) == %{pin(c.options) | enabled: false}
    assert {:ok, 0} = Operator.sweep(c.options)
    assert {:error, :forbidden} = Operator.sweep(c.options, c.id)

    next = Keyword.put(c.options, :policy_version, 9)
    assert {:error, :conflict} = Operator.provision(next, 8)
    assert {:ok, :applied} = Operator.provision(next, 7)
    assert {:ok, :unchanged} = Operator.provision(next, 7)
    assert {:error, :conflict} = Operator.disable(c.deployment, 7)
    assert {:error, :invalid_generation} = Operator.provision(c.options, 9)
    assert {:error, :conflict} = Operator.provision(c.options, :absent)
    assert Storage.pin(c.deployment) == pin(next)
    assert events(c) == [{:policy_activated, 7}, {:policy_disabled, 7}, {:policy_activated, 9}]
  end

  test "a failed ledger insert rolls back provisioning, rotation and disable", c do
    Repo.query!("""
    ALTER TABLE runtime_access_events ADD CONSTRAINT reject_operator
    CHECK (generation <> 8 AND operation <> 'policy_disabled') NOT VALID
    """)

    next = Keyword.put(c.options, :policy_version, 8)

    log =
      capture_log(fn ->
        assert {:error, :audit_unavailable} = Operator.provision(next, :absent)
        assert Storage.pin(c.deployment) == :error
        assert {:ok, :applied} = Operator.provision(c.options, :absent)
        assert {:error, :audit_unavailable} = Operator.provision(next, 7)
        assert {:error, :audit_unavailable} = Operator.disable(c.deployment, 7)
      end)

    assert log =~ "Runtime audit unavailable"
    refute log =~ pin(next).digest
    refute log =~ c.deployment
    assert Storage.pin(c.deployment) == pin(c.options)
    assert events(c) == [{:policy_activated, 7}]
  end

  test "a read-only login cannot disable or acknowledge a retry", c do
    assert {:ok, :applied} = Operator.provision(c.options, :absent)
    Repo.query!("SET LOCAL ROLE pg_read_all_data")
    assert {:error, :forbidden} = Operator.disable(c.deployment, 7)
    assert {:error, :forbidden} = Operator.provision(c.options, :absent)
    Repo.query!("RESET ROLE")
    assert Storage.pin(c.deployment) == pin(c.options)
    assert events(c) == [{:policy_activated, 7}]
  end

  test "an active collector loses its lease on the first renewal after disable", c do
    assert {:ok, :applied} = Operator.provision(c.options, :absent)
    {:ok, policy} = Policy.parse(c.options)

    sources = %{
      pin: fn -> Storage.pin(c.deployment) end,
      account: fn id -> %Account{id: id, status: :active} end,
      ledger_ready: &Audit.ready/0
    }

    lease = start_supervised!({Lease, policy: policy, account_id: c.id, sources: sources})
    ref = Process.monitor(lease)
    assert Lease.valid?(lease, Policy.pin(policy), c.id)
    assert {:ok, :applied} = Operator.disable(c.deployment, 7)
    send(lease, :renew)
    assert_receive {:DOWN, ^ref, :process, ^lease, :normal}, 1_000
    refute Lease.valid?(lease, Policy.pin(policy), c.id)
  end

  @tag :race
  test "two independent connections rotating from the same generation have one winner", c do
    schema = prepare_race()
    with_schema(schema, fn -> race(c, schema) end)
  end

  defp race(c, schema) do
    assert {:ok, :applied} = Operator.provision(c.options, :absent)
    parent = self()

    tasks =
      for generation <- [8, 9] do
        options = Keyword.put(c.options, :policy_version, generation)
        Task.async(fn -> rotate(parent, schema, options) end)
      end

    for _ <- tasks, do: assert_receive(:ready, 5_000)
    for task <- tasks, do: send(task.pid, :go)
    results = Task.await_many(tasks)
    assert [winner] = for({{:ok, :applied}, options} <- results, do: options)
    assert [loser] = for({{:error, :conflict}, options} <- results, do: options)
    assert {:error, :conflict} = Operator.provision(loser, 7)
    assert Storage.pin(c.deployment) == pin(winner)
    assert events(c) == [{:policy_activated, 7}, {:policy_activated, winner[:policy_version]}]
  end

  defp rotate(parent, schema, options) do
    :ok = Sandbox.checkout(Repo, sandbox: false)

    with_schema(schema, fn ->
      send(parent, :ready)
      assert_receive :go, 5_000
      {Operator.provision(options, 7), options}
    end)
  end

  defp pin(options) do
    {:ok, policy} = Policy.parse(options)
    Policy.pin(policy)
  end

  defp events(c) do
    Repo.all(
      from(e in AccessEvent,
        where: e.deployment == ^c.deployment,
        order_by: [e.generation, e.operation],
        select: {e.operation, e.generation}
      )
    )
  end

  # Independent commits require a disposable ledger because it is append-only.
  defp prepare_race do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    schema = "operator_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    Repo.query!("CREATE SCHEMA #{schema}")

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> Repo.query!("DROP SCHEMA #{schema} CASCADE") end)
    end)

    Repo.query!(
      "CREATE TABLE #{schema}.runtime_policy_pins (LIKE runtime_policy_pins INCLUDING ALL)"
    )

    Repo.query!("""
    CREATE TABLE #{schema}.runtime_access_events (LIKE runtime_access_events INCLUDING ALL)
    PARTITION BY RANGE (at)
    """)

    Repo.query!(
      "CREATE TABLE #{schema}.events PARTITION OF #{schema}.runtime_access_events DEFAULT"
    )

    schema
  end

  defp with_schema(schema, fun) do
    Repo.query!("SET search_path TO #{schema}")
    fun.()
  after
    Repo.query!("RESET search_path")
  end
end
