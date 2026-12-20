defmodule GoodBase.Spending.DrainTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  import GoodBase.AccountsFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Authorization, Repo, Spending, TestEnv}
  alias GoodBase.Spending.{AlertJob, Call, Gate, ReconcileJob, SweepJob}

  defmodule Fake do
    alias GoodBase.Repo

    def authorize(_, _), do: :ok
    def bound(_, _), do: {:ok, %{"tokens" => 10}}

    def lookup(id) do
      send(self(), {:lookup, id, Repo.in_transaction?()})

      case Process.get(:lookup, :confirm) do
        fun when is_function(fun, 1) -> fun.(id)
        :confirm -> {:confirmed, :found, %{"tokens" => 3}, id}
      end
    end

    def deliver(key) do
      send(self(), {:alert, key, Repo.in_transaction?()})
      Process.get(:delivery, :ok)
    end

    def send_once(:timeout, _, _), do: raise("provider timeout")
    def send_once(n, _, id), do: {:confirmed, :success, %{"tokens" => n}, id}
  end

  @line %{"rate" => 1, "increment" => 1, "minimum" => 0, "block" => 1}
  @limits %{"money" => 10, "calls" => 2}
  @event [:goodbase, :spending, :maintenance, :stop]

  setup do
    op = %{
      adapter: Fake,
      permission: "files:view",
      provider: "fake",
      project: "demo",
      sku: "tiny",
      rule: "rule",
      version: "v1",
      policy: %{classification: "public", redaction: "strict", tools: []},
      timeout: 10,
      maximum: %{"tokens" => 10},
      price_ceiling: 10,
      lifetime: @limits,
      lines: %{"tokens" => @line},
      starts: 0,
      ends: 4_000_000_000,
      secret: :crypto.strong_rand_bytes(32)
    }

    TestEnv.put_env_on_exit(:goodbase, Spending, alert_sink: Fake, operations: %{"demo" => op})
    :ok = Sandbox.checkout(Repo)

    admin = user_scope_fixture(superadmin_fixture())
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    {:ok, scope} = Authorization.load_scope(user_scope_fixture(user), account)

    targets = [
      "installation",
      "account/" <> account.id,
      "principal/" <> user.id,
      "operation/" <> account.id <> "/demo",
      "rule/" <> account.id <> "/rule",
      "provider/fake",
      "sku/tiny"
    ]

    for target <- targets do
      assert {:ok, 1} = Spending.set_policy(admin, target, 0, @limits, "test")
    end

    {:ok, id} = Spending.open(scope, "demo", Ecto.UUID.generate())
    %{admin: admin, scope: scope, id: id, op: op, targets: targets}
  end

  defp expire, do: Repo.update_all(Call, set: [due_at: DateTime.add(DateTime.utc_now(), -120)])

  defp attach do
    ref = make_ref()
    test = self()

    :telemetry.attach(
      inspect(ref),
      @event,
      fn _, measurements, meta, _ -> send(test, {:maintenance, meta, measurements}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(inspect(ref)) end)
  end

  test "sweep job releases an expired reservation, even during a dispatch stop", %{
    scope: s,
    id: id,
    admin: a
  } do
    attach()
    {:ok, {:reserved, call}} = Gate.reserve(s, id, "one", 2)
    assert {:ok, 2} = Spending.pause(a, "installation", 1, true, "stop")
    expire()

    assert %{result: :drained, counts: %{calls: 1, processed: 1}} = SweepJob.run()
    assert {:ok, %{state: "cancelled"}} = Spending.receipt(s, call.id)

    assert_received {:maintenance, %{task: :sweep, result: :drained},
                     %{processed: 1, duration: d}}
                    when is_integer(d)

    assert %{result: :drained, counts: %{processed: 0}} = SweepJob.run()
  end

  test "sweep job skips immediately while another session holds the sweep lock", %{
    scope: s,
    id: id
  } do
    attach()
    {:ok, {:reserved, call}} = Gate.reserve(s, id, "one", 2)
    expire()

    {:ok, other} = Postgrex.start_link(Keyword.drop(Repo.config(), [:pool, :pool_size]))
    Postgrex.query!(other, "SELECT pg_advisory_lock(hashtext('spending_sweep'))", [])

    try do
      assert %{result: :skipped, counts: %{calls: 0, processed: 0}} = SweepJob.run()
      assert_received {:maintenance, %{task: :sweep, result: :skipped}, %{calls: 0}}
      assert {:ok, %{state: "reserved"}} = Spending.receipt(s, call.id)
    after
      GenServer.stop(other)
    end
  end

  test "reconcile job settles an uncertain call through the adapter lookup", %{scope: s, id: id} do
    assert {:error, :uncertain, %{id: call}} = Spending.call(s, id, 1, :timeout)
    expire()

    assert %{result: :drained, counts: %{calls: 2, settled: 1, pending: 0, errors: 0}} =
             ReconcileJob.run()

    assert_received {:lookup, ^call, false}
    assert {:ok, %{state: "confirmed", units: %{"money" => 3}}} = Spending.receipt(s, call)
  end

  test "reconcile job continues past lookup errors so other calls settle, and stops after repeated errors",
       %{admin: admin, scope: s, op: op, targets: targets} do
    high = %{"money" => 200, "calls" => 20}

    TestEnv.merge_keyword_env(:goodbase, Spending,
      operations: %{"demo" => %{op | lifetime: high}}
    )

    for target <- targets do
      assert {:ok, 2} = Spending.set_policy(admin, target, 1, high, "test")
    end

    {:ok, exec_id} = Spending.open(s, "demo", Ecto.UUID.generate())
    assert {:error, :uncertain, %{id: failing}} = Spending.call(s, exec_id, 1, :timeout)
    assert {:error, :uncertain, %{id: healthy}} = Spending.call(s, exec_id, 2, :timeout)

    now = DateTime.utc_now()

    Repo.update_all(from(c in Call, where: c.id == ^failing),
      set: [due_at: DateTime.add(now, -180)]
    )

    Repo.update_all(from(c in Call, where: c.id == ^healthy),
      set: [due_at: DateTime.add(now, -120)]
    )

    Process.put(:lookup, fn
      ^failing -> raise "provider outage"
      ^healthy -> {:confirmed, :found, %{"tokens" => 3}, healthy}
    end)

    assert %{result: :drained, counts: %{calls: 3, processed: 1, settled: 1, errors: 1}} =
             ReconcileJob.run()

    assert {:ok, %{state: "uncertain"}} = Spending.receipt(s, failing)
    assert {:ok, %{state: "confirmed", units: %{"money" => 3}}} = Spending.receipt(s, healthy)

    for seq <- 3..13 do
      assert {:error, :uncertain, _} = Spending.call(s, exec_id, seq, :timeout)
    end

    expire()
    Process.put(:lookup, fn _ -> raise "provider outage" end)

    assert %{result: :error, counts: %{calls: 10, processed: 0, errors: 10}} = ReconcileJob.run()
  end

  test "alert job delivers due alerts to the sink outside transactions", %{scope: s, id: id} do
    Repo.delete_all("spending_alerts")
    assert {:ok, :success, _} = Spending.call(s, id, 1, 4)
    %{rows: [[due]]} = Repo.query!("SELECT count(*) FROM spending_alerts")
    assert due > 0

    assert %{result: :drained, counts: %{processed: ^due}} = AlertJob.run()
    assert_received {:alert, _key, false}

    assert %{rows: [[0]]} =
             Repo.query!("SELECT count(*) FROM spending_alerts WHERE due_at IS NOT NULL")
  end

  test "alert job stops on the first sink failure", %{scope: s, id: id} do
    Repo.delete_all("spending_alerts")
    assert {:ok, :success, _} = Spending.call(s, id, 1, 4)
    Process.put(:delivery, {:error, :offline})

    assert %{result: :error, counts: %{calls: 1, processed: 0, errors: 1}} = AlertJob.run()
  end

  test "caps and the time budget bound each run", %{scope: s, id: id} do
    attach()
    Repo.delete_all("spending_alerts")
    assert {:ok, :success, _} = Spending.call(s, id, 1, 4)

    assert %{result: :cap, counts: %{calls: 3, processed: 3}} = AlertJob.run(alerts: 3)
    assert_received {:maintenance, %{task: :alerts, result: :cap}, %{processed: 3}}

    assert %{result: :budget, counts: %{calls: 0}} = AlertJob.run(budget_ms: 0)

    TestEnv.merge_keyword_env(:goodbase, Spending, maintenance: [alerts: 2])
    assert %{result: :cap, counts: %{processed: 2}} = AlertJob.run()

    assert %{result: :disabled} = AlertJob.run(alerts: 0)
  end

  test "disabled Spending or a missing sink does nothing", %{scope: s, id: id} do
    {:ok, {:reserved, call}} = Gate.reserve(s, id, "one", 2)
    expire()
    TestEnv.merge_keyword_env(:goodbase, Spending, enabled: false)

    for job <- [SweepJob, ReconcileJob, AlertJob] do
      assert %{result: :disabled, counts: %{calls: 0}} = job.run()
    end

    refute_received {:alert, _, _}
    assert {:ok, %{state: "reserved"}} = Spending.receipt(s, call.id)

    TestEnv.merge_keyword_env(:goodbase, Spending, enabled: true, alert_sink: nil)
    assert %{result: :disabled} = AlertJob.run()
    assert %{result: :drained, counts: %{processed: 1}} = SweepJob.run()
  end
end
