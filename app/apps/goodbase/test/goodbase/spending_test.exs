defmodule GoodBase.SpendingTest do
  use ExUnit.Case, async: false
  import GoodBase.AccountsFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.AccountProfiles.{Assignment, Profile}
  alias GoodBase.{Authorization, Repo, Spending, TestEnv}
  alias GoodBase.Spending.{Call, Gate, Price, Report, Settlement}

  defmodule Fake do
    def authorize(_, _), do: Process.get(:authorization, :ok)
    def bound(_, _), do: {:ok, %{"tokens" => 10}}

    def lookup(id) do
      send(self(), {:lookup, id, Repo.in_transaction?()})
      {:confirmed, :found, %{"tokens" => 3}, id}
    end

    def deliver(key) do
      send(self(), {:alert, key, Repo.in_transaction?()})
      Process.get(:delivery, :ok)
    end

    def send_once(request, _, id) do
      send(
        Application.fetch_env!(:goodbase, :spending_test_pid),
        {:sent, id, Repo.in_transaction?()}
      )

      case request do
        :timeout -> raise "provider timeout"
        :partial -> {:confirmed, :success, %{}, "partial"}
        :free -> {:unbilled, id}
        n -> {:confirmed, :success, %{"tokens" => n}, id}
      end
    end
  end

  @line %{"rate" => 1, "increment" => 1, "minimum" => 0, "block" => 1}
  @limits %{"money" => 10, "calls" => 2}
  setup context do
    TestEnv.put_env_on_exit(:goodbase, :spending_test_pid, self())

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

    if context[:committed] do
      Sandbox.unboxed_run(Repo, &fixtures/0)
    else
      :ok = Sandbox.checkout(Repo)
      fixtures()
    end
  end

  defp fixtures do
    admin = user_scope_fixture(superadmin_fixture())
    user = user_fixture()
    account = account_fixture()
    account_user_fixture(user, account, :owner)
    {:ok, scope} = Authorization.load_scope(user_scope_fixture(user), account)

    for target <- [
          "installation",
          "account/" <> account.id,
          "principal/" <> user.id,
          "operation/" <> account.id <> "/demo",
          "rule/" <> account.id <> "/rule",
          "provider/fake",
          "sku/tiny"
        ] do
      assert {:ok, 1} = Spending.set_policy(admin, target, 0, @limits, "test")
    end

    origin = Ecto.UUID.generate()
    assert {:ok, id} = Spending.open(scope, "demo", origin)
    %{admin: admin, scope: scope, id: id, origin: origin}
  end

  test "rounding and invalid price vectors" do
    assert {:ok, %{"money" => 7}} =
             Price.charge(%{"x" => %{@line | "rate" => 5, "block" => 3, "increment" => 2}}, %{
               "x" => 3
             })

    for n <- [-1, 1.0, 9_223_372_036_854_775_808] do
      assert {:error, :unpriced} = Price.charge(%{"x" => @line}, %{"x" => n})
    end
  end

  test "one delivery, pinned receipt and all bucket deltas", %{scope: s, id: id, origin: origin} do
    assert {:ok, ^id} = Spending.open(s, "demo", origin)
    assert {:ok, :success, %{id: call, units: %{"money" => 4}}} = Spending.call(s, id, "one", 4)
    assert_received {:sent, ^call, false}
    assert {:existing, %{id: ^call}} = Spending.call(s, id, "one", 4)
    assert {:error, :conflict, _} = Spending.call(s, id, "one", 5)
    assert {:error, :daily_limit, _} = Spending.call(s, id, "two", 5)
    refute_received {:sent, _, _}

    assert %{rows: [[10]]} =
             Repo.query!("SELECT count(*) FROM spending_buckets WHERE exposure->>'money'='4'")

    assert {:ok, %{totals: %{"confirmed" => %{"money" => 4}}}} =
             Spending.usage(s, %{from: Date.utc_today(), to: Date.utc_today()})
  end

  test "unavailable Repo before reserve fails closed without a send", %{scope: s, id: id} do
    previous = Repo.put_dynamic_repo(:disconnected)

    try do
      assert {:error, :unavailable, %{}} = Spending.call(s, id, "offline", 1)
      refute_received {:sent, _, _}
    after
      Repo.put_dynamic_repo(previous)
    end
  end

  test "reassignment and account window changes preserve both monthly balances", %{
    scope: s,
    admin: a
  } do
    values = %{"spending.monthly.total" => 15, "spending.monthly.category.other" => 15}
    first = Repo.insert!(%Profile{key: "first", label: "First", values: values})
    second = Repo.insert!(%Profile{key: "second", label: "Second", values: values})
    assignment = Repo.insert!(%Assignment{account_id: s.account.id, profile_id: first.id})
    {:ok, id} = Spending.open(s, "demo", Ecto.UUID.generate())
    assert {:ok, :success, %{period: day}} = Spending.call(s, id, "first", 6)
    Repo.update!(Ecto.Changeset.change(assignment, profile_id: second.id))

    assert {:ok, 2} =
             Spending.set_policy(a, "account/" <> s.account.id, 1, @limits, "weekly",
               window: "weekly"
             )

    for target <- [
          "installation",
          "principal/" <> s.user.id,
          "operation/" <> s.account.id <> "/demo",
          "rule/" <> s.account.id <> "/rule",
          "provider/fake",
          "sku/tiny"
        ] do
      assert {:ok, 2} =
               Spending.set_policy(a, target, 1, %{"money" => 100, "calls" => 100}, "raise")
    end

    {:ok, next} = Spending.open(s, "demo", Ecto.UUID.generate())
    assert {:error, :period_limit, %{window: "monthly"}} = Spending.call(s, next, "second", 1)
    opts = %{from: day, to: day}
    assert {:ok, %{totals: %{exposure: 6}}} = Report.summary(a, {:profile, first.id}, opts)
    assert {:ok, %{totals: %{exposure: 0}}} = Report.summary(a, {:profile, second.id}, opts)

    assert %{rows: [[2]]} =
             Repo.query!(
               "SELECT count(*) FROM spending_buckets WHERE key LIKE 'month/%/financial/%' AND exposure->>'money'='6'"
             )

    assert {:ok, :balanced} = Spending.verify(a, false, "verify")
  end

  test "partial evidence holds, estimate and correction are revision guarded", %{
    scope: s,
    id: id,
    admin: a
  } do
    assert {:error, :uncertain, %{id: c}} = Spending.call(s, id, "one", :partial)
    assert {:ok, %{state: "uncertain", revision: rev}} = Spending.receipt(s, c)
    assert {:error, :forbidden} = Spending.resolve(s, c, rev, :unbilled, "bill", "review")
    assert {:ok, %{revision: next}} = Spending.resolve(a, c, rev, :estimate, "missing", "review")
    assert {:error, :stale} = Spending.resolve(a, c, rev, :unbilled, "bill", "review")

    assert {:ok, %{units: %{"money" => 2}}} =
             Spending.resolve(a, c, next, {:confirmed, %{"tokens" => 2}}, "bill", "review")
  end

  test "paused generation fences unsent claims and revocation is checked", %{
    scope: s,
    id: id,
    admin: a
  } do
    assert {:ok, {:reserved, c}} = Gate.reserve(s, id, "one", 2)
    assert {:ok, 2} = Spending.pause(a, "installation", 1, true, "stop")
    assert {:ok, 3} = Spending.pause(a, "installation", 2, false, "resume")
    assert {:error, :stale} = Gate.claim(s, c, 2)
    Process.put(:authorization, :denied)
    assert {:error, :forbidden} = Gate.claim(s, c, 2)
    refute_received {:sent, _, _}
  end

  test "expired holds release only before claim", %{scope: s, id: id} do
    {:ok, {:reserved, _}} = Gate.reserve(s, id, "one", 2)
    expire()
    assert {:ok, 1} = Spending.sweep()
    {:ok, {:reserved, c}} = Gate.reserve(s, id, "two", 2)
    {:ok, _} = Gate.claim(s, c, 2)
    expire()
    assert {:ok, 1} = Spending.sweep()
    assert {:ok, %{state: "uncertain", units: %{"money" => 10}}} = Spending.receipt(s, c.id)
  end

  defp expire, do: Repo.update_all(Call, set: [due_at: DateTime.utc_now() |> DateTime.add(-120)])

  test "unbilled dispatch consumes one slot and overrun freezes SKU", %{scope: s, id: id} do
    assert {:ok, :unbilled, %{units: %{"calls" => 1, "money" => 0}}} =
             Spending.call(s, id, 1, :free)

    assert {:ok, :success, %{units: %{"money" => 11}}} = Spending.call(s, id, 2, 11)
    assert {:error, :paused, _} = Spending.call(s, id, 3, 0)
  end

  test "outer transaction cannot dispatch", %{scope: s, id: id} do
    assert {:ok, {:error, :transaction, _}} =
             Repo.transaction(fn -> Spending.call(s, id, "one", 1) end)

    refute_received {:sent, _, _}
  end

  test "lookup settles ambiguous delivery once without resending", %{scope: s, id: id} do
    assert {:error, :uncertain, %{id: call}} = Spending.call(s, id, 1, :timeout)
    assert_received {:sent, ^call, false}
    assert {:existing, %{state: "uncertain"}} = Spending.call(s, id, 1, :timeout)
    expire()
    TestEnv.merge_keyword_env(:goodbase, Spending, enabled: false)
    assert {:error, :paused} = Spending.open(s, "demo", Ecto.UUID.generate())
    assert {:ok, :settled} = Spending.reconcile()
    assert_received {:lookup, ^call, false}
    assert {:ok, :idle} = Spending.reconcile()
    refute_received {:sent, _, _}
  end

  test "journal detects and rebuilds drift under a durable stop", %{scope: s, id: id, admin: a} do
    assert {:ok, :success, _} = Spending.call(s, id, 1, 4)
    assert {:ok, :balanced} = Spending.verify(a, false, "check")
    Repo.query!("UPDATE spending_buckets SET exposure='{}'")
    assert {:ok, {:paused, 2}} = Spending.verify(a, false, "check")
    assert {:ok, {:paused, 3}} = Spending.verify(a, true, "repair")
    assert {:ok, :balanced} = Spending.verify(a, false, "verify")
    assert {:error, :paused, _} = Spending.call(s, id, 2, 2)
  end

  test "threshold delivery retries the same key after failure", %{scope: s, id: id} do
    Repo.delete_all("spending_alerts")
    assert {:ok, :success, _} = Spending.call(s, id, 1, 4)
    assert %{rows: [[16]]} = Repo.query!("SELECT count(*) FROM spending_alerts")
    Process.put(:delivery, {:error, :offline})
    assert {:error, :offline} = Spending.deliver_alert()
    assert_received {:alert, key, false}

    Repo.query!(
      "UPDATE spending_alerts SET due_at=clock_timestamp()-interval '1 hour' WHERE key=$1",
      [key]
    )

    Process.delete(:delivery)
    assert {:ok, :delivered} = Spending.deliver_alert()
    assert_received {:alert, ^key, false}
  end

  test "late rule denial rolls back earlier updates and alerts", %{scope: s, id: id, admin: a} do
    assert {:ok, 2} =
             Spending.set_policy(
               a,
               "rule/" <> s.account.id <> "/rule",
               1,
               %{@limits | "calls" => 0},
               "zero"
             )

    assert {:error, :daily_limit, %{reset_at: reset}} = Spending.call(s, id, 1, 5)
    assert DateTime.to_time(reset) == ~T[00:00:00]
    assert Repo.aggregate(Call, :count) == 0
    assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM spending_buckets")
    refute_received {:sent, _, _}
  end

  test "other tenants cannot read receipts or reuse execution references", %{scope: s, id: id} do
    assert {:ok, _, %{id: call}} = Spending.call(s, id, 1, 2)
    account = account_fixture()
    account_user_fixture(s.user, account, :owner)
    {:ok, foreign} = Authorization.load_scope(s, account)
    assert {:error, :not_found} = Spending.receipt(foreign, call)
    assert {:error, :not_found, _} = Spending.call(foreign, id, 1, 2)

    assert {:ok, %{totals: %{}}} =
             Spending.usage(foreign, %{from: Date.utc_today(), to: Date.utc_today()})

    assert {:error, :forbidden} = Spending.pause(s, "installation", 1, true, "stop")

    assert {:error, :forbidden} =
             Spending.set_policy(
               s,
               "account/" <> s.account.id,
               1,
               %{@limits | "money" => 11},
               "raise"
             )
  end

  test "audit failure rolls back both policy and journal", %{admin: a} do
    TestEnv.put_env_on_exit(:goodbase, GoodBase.Audit, sinks: [GoodBase.FailedAuditSink])
    assert {:error, :unavailable} = Spending.pause(a, "installation", 1, true, "stop")

    assert %{rows: [[false, 1]]} =
             Repo.query!(
               "SELECT paused,revision FROM spending_controls WHERE target='installation'"
             )

    assert %{rows: [[1]]} =
             Repo.query!("SELECT count(*) FROM spending_journal WHERE subject='installation'")
  end

  test "a service account's own credential never spends, a person without authority does", %{
    scope: s,
    id: id
  } do
    token = service_account_api_key_fixture(s.account, permissions: ["files:view"])
    {:ok, %{scope: service}} = GoodBase.Credentials.authenticate_bearer(token, channel: :api)
    assert {:ok, _} = Authorization.authorize(service, "files:view")

    for scope <- [service, %{s | service_credential: service.service_credential}] do
      assert {:error, :forbidden} = Spending.open(scope, "demo", Ecto.UUID.generate())
      assert {:error, :forbidden, _} = Spending.call(scope, id, "one", 1)
      assert {:error, :forbidden} = Gate.reserve(scope, id, "one", 1)
    end

    refute_received {:sent, _, _}
    assert Repo.aggregate(Call, :count) == 0

    assert {:ok, own} = Spending.open(s, "demo", Ecto.UUID.generate(), nil)
    assert {:ok, :success, _} = Spending.call(s, own, "one", 1)
  end

  test "unknown operations, expired prices and impersonated edits fail closed", %{
    admin: a,
    scope: s,
    id: id
  } do
    assert {:error, :paused} = Spending.open(s, "missing", Ecto.UUID.generate())

    assert {:error, :forbidden} =
             Spending.pause(%{a | impersonator: %{}}, "installation", 1, true, "stop")

    TestEnv.merge_keyword_env(:goodbase, Spending,
      operations: %{"demo" => %{Gate.operation("demo") | ends: 1}}
    )

    assert {:error, :unpriced, _} = Spending.call(s, id, 1, 1)
    refute_received {:sent, _, _}
  end

  test "repeated provider confirmation is idempotent and conflicts keep the first charge", %{
    scope: s,
    id: id
  } do
    {:ok, {:reserved, reserved}} = Gate.reserve(s, id, 1, 2)
    {:ok, {sending, _}} = Gate.claim(s, reserved, 2)
    evidence = {:confirmed, :success, %{"tokens" => 2}, "receipt"}
    assert {:ok, {settled, :success}} = Settlement.finalize(sending, evidence)
    assert {:ok, {^settled, :success}} = Settlement.finalize(sending, evidence)

    assert {:ok, {^settled, :unknown}} =
             Settlement.finalize(sending, {:unbilled, "other"})

    assert %{rows: [[3]]} =
             Repo.query!("SELECT count(*) FROM spending_journal WHERE subject=$1", [sending.id])
  end

  test "membership revoked after reservation cannot claim", %{scope: s, id: id} do
    {:ok, {:reserved, c}} = Gate.reserve(s, id, 1, 2)
    Repo.update!(Ecto.Changeset.change(s.account_user, locked_at: DateTime.utc_now()))
    assert {:error, _} = Gate.claim(s, c, 2)
    assert {:ok, :done} = Settlement.cancel(c.id)
    assert Repo.get!(Call, c.id).state == "cancelled"
    refute_received {:sent, _, _}
  end

  test "reconciliation uses original price after rotation", %{scope: s, id: id} do
    assert {:error, :uncertain, %{id: call}} = Spending.call(s, id, 1, :timeout)

    replacement = %{
      Gate.operation("demo")
      | version: "v2",
        lines: %{"tokens" => %{@line | "rate" => 4}}
    }

    TestEnv.merge_keyword_env(:goodbase, Spending, operations: %{"demo" => replacement})
    expire()
    assert {:ok, :settled} = Spending.reconcile()
    assert {:ok, %{units: %{"money" => 3}}} = Spending.receipt(s, call)
  end

  for {window, prefix} <- [{"weekly", "week"}, {"monthly", "month"}] do
    test "#{window} controls bucket by UTC period and report the reset", %{
      scope: s,
      id: id,
      admin: a
    } do
      target = "operation/" <> s.account.id <> "/demo"
      limits = %{@limits | "calls" => 1}

      assert {:ok, 2} =
               Spending.set_policy(a, target, 1, limits, "window", window: unquote(window))

      assert {:ok, :unbilled, _} = Spending.call(s, id, 1, :free)
      assert_received {:sent, _, false}

      today = Date.utc_today()

      start =
        if unquote(window) == "weekly",
          do: Date.beginning_of_week(today),
          else: Date.beginning_of_month(today)

      key = unquote(prefix) <> "/" <> Date.to_iso8601(start) <> "/" <> target <> "/generation/2"

      assert %{rows: [[1]]} =
               Repo.query!("SELECT count(*) FROM spending_buckets WHERE key = $1", [key])

      assert {:error, :period_limit, %{reset_at: reset, window: unquote(window)}} =
               Spending.call(s, id, 2, 1)

      next =
        if unquote(window) == "weekly",
          do: Date.add(start, 7),
          else: Date.shift(start, month: 1)

      assert reset == DateTime.new!(next, ~T[00:00:00], "Etc/UTC")
      refute_received {:sent, _, _}
    end
  end

  test "returning to daily starts a fresh generation", %{scope: s, admin: a, id: id} do
    target = "operation/" <> s.account.id <> "/demo"
    assert {:ok, :unbilled, _} = Spending.call(s, id, "first", :free)
    assert {:ok, 2} = Spending.set_policy(a, target, 1, @limits, "week", window: "weekly")
    assert {:ok, 3} = Spending.set_policy(a, target, 2, @limits, "day", window: "daily")
    assert {:ok, %{used: used}} = Spending.policy(s, target)
    assert Map.get(used, "calls", 0) == 0
  end

  test "daily denials name their window", %{scope: s, id: id} do
    assert {:ok, :success, _} = Spending.call(s, id, "one", 4)
    assert {:error, :daily_limit, %{window: "daily"}} = Spending.call(s, id, "two", 5)
  end

  test "only an administrator changes a window", %{scope: s, admin: a} do
    target = "account/" <> s.account.id
    tighter = %{@limits | "money" => 9}

    assert {:error, :forbidden} =
             Spending.set_policy(s, target, 1, tighter, "longer", window: "monthly")

    assert {:error, :invalid} =
             Spending.set_policy(a, target, 1, @limits, "bad", window: "hourly")

    assert {:ok, 2} = Spending.set_policy(a, target, 1, @limits, "monthly", window: "monthly")
    assert {:ok, 3} = Spending.set_policy(s, target, 2, tighter, "tighten")

    assert %{rows: [["monthly"]]} =
             Repo.query!("SELECT limit_window FROM spending_controls WHERE target = $1", [target])
  end

  describe "policy/2" do
    test "returns the limits, window, usage and reset of an account target", %{
      scope: s,
      id: id,
      admin: a
    } do
      target = "account/" <> s.account.id
      assert {:ok, 2} = Spending.set_policy(a, target, 1, @limits, "monthly", window: "monthly")
      assert {:ok, :success, _} = Spending.call(s, id, 1, 3)

      start = Date.beginning_of_month(Date.utc_today())

      assert {:ok, policy} = Spending.policy(s, target)

      assert %{
               target: ^target,
               revision: 2,
               window: "monthly",
               limits: @limits,
               paused: false,
               used: %{"money" => 3, "calls" => 1}
             } = policy

      assert policy.reset_at ==
               DateTime.new!(Date.shift(start, month: 1), ~T[00:00:00], "Etc/UTC")

      assert {:ok, 3} = Spending.pause(s, target, 2, true, "stop")
      assert {:ok, %{paused: true, revision: 3}} = Spending.policy(s, target)

      operation = "operation/" <> s.account.id <> "/demo"
      assert {:ok, %{window: "daily", revision: 1}} = Spending.policy(s, operation)
      assert {:ok, %{window: "daily"}} = Spending.policy(a, "installation")
    end

    test "requires spending:view in the target's account", %{scope: s} do
      member = user_fixture()
      account_user_fixture(member, s.account, :member)
      {:ok, viewer} = Authorization.load_scope(user_scope_fixture(member), s.account)
      target = "account/" <> s.account.id
      assert {:error, :unauthorized} = Spending.policy(viewer, target)

      other = account_fixture()
      assert {:error, :forbidden} = Spending.policy(s, "account/" <> other.id)
      assert {:error, :forbidden} = Spending.policy(s, "operation/" <> other.id <> "/demo")
      assert {:error, :forbidden} = Spending.policy(s, "installation")
      assert {:error, :forbidden} = Spending.policy(%{s | impersonator: %{}}, target)
      assert {:error, :invalid} = Spending.policy(s, "account/not a label")
    end

    test "a target without a control reads as unconfigured", %{scope: s} do
      target = "rule/" <> s.account.id <> "/other"

      assert {:ok,
              %{
                target: ^target,
                revision: 0,
                window: nil,
                limits: %{},
                paused: false,
                used: %{},
                reset_at: nil
              }} = Spending.policy(s, target)
    end
  end

  test "operations may pin a bounded list of unique tool labels", %{scope: s} do
    op = Gate.operation("demo")

    for {tools, result} <- [
          {["lookup", "search.v2"], :ok},
          {["lookup", "lookup"], :unpriced},
          {["not a label"], :unpriced},
          {Enum.map(1..129, &"tool_#{&1}"), :unpriced},
          {nil, :unpriced}
        ] do
      policy = %{op.policy | tools: tools}

      TestEnv.merge_keyword_env(:goodbase, Spending,
        operations: %{"demo" => %{op | policy: policy}}
      )

      case result do
        :ok -> assert {:ok, _} = Spending.open(s, "demo", Ecto.UUID.generate())
        reason -> assert {:error, ^reason} = Spending.open(s, "demo", Ecto.UUID.generate())
      end
    end
  end

  test "per-execution quantity limit survives a looser definition", %{scope: s} do
    op = Gate.operation("demo")
    tighter = %{op | lifetime: Map.put(op.lifetime, "tokens", 9)}
    TestEnv.merge_keyword_env(:goodbase, Spending, operations: %{"demo" => tighter})
    {:ok, id} = Spending.open(s, "demo", Ecto.UUID.generate())
    TestEnv.merge_keyword_env(:goodbase, Spending, operations: %{"demo" => op})
    assert {:error, :execution_limit, _} = Spending.call(s, id, 1, 1)
    refute_received {:sent, _, _}
  end

  test "database failure on a later bucket leaves no partial reservation", %{scope: s, id: id} do
    Repo.query!(
      "ALTER TABLE spending_buckets ADD CONSTRAINT reject_rule CHECK (key NOT LIKE '%/rule/%')"
    )

    assert {:error, :unavailable, _} = Spending.call(s, id, 1, 2)
    assert Repo.aggregate(Call, :count) == 0
    assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM spending_buckets")
    refute_received {:sent, _, _}
  end

  if (System.get_env("MIX_TEST_PARTITION") || "") =~ ~r/^_spending_race_[0-9]+$/ do
    @tag :committed
    test "independent commits race the final allowance", %{scope: s, id: id} do
      mode = System.get_env("SPENDING_RACE", "money")

      if mode == "calls" do
        Sandbox.unboxed_run(Repo, fn ->
          assert {:ok, :unbilled, _} = Spending.call(s, id, :initial, :free)
        end)

        assert_received {:sent, _, false}
      end

      parent = self()

      tasks =
        for effect <- 1..4 do
          Task.async(fn ->
            Sandbox.unboxed_run(Repo, fn ->
              send(parent, {:ready, self()})

              receive do
                :go ->
                  Spending.call(
                    s,
                    id,
                    if(mode == "duplicate", do: 1, else: effect),
                    if(mode == "calls", do: 0, else: 10)
                  )
              end
            end)
          end)
        end

      for _ <- tasks, do: assert_receive({:ready, _}, 3000)
      for task <- tasks, do: send(task.pid, :go)
      results = Task.await_many(tasks)
      assert Enum.count(results, &match?({:ok, :success, _}, &1)) == 1

      if mode == "duplicate" do
        assert Enum.count(results, &match?({:existing, _}, &1)) == 3
      else
        assert Enum.count(results, &match?({:error, :daily_limit, _}, &1)) == 3
      end

      assert_received {:sent, _, false}
      refute_received {:sent, _, _}
    end
  end
end
