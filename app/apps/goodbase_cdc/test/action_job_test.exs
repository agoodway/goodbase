defmodule GoodBase.CDC.ActionJobTest do
  use ExUnit.Case, async: false
  import GoodBase.AccountsFixtures
  import GoodBase.AuthorizationFixtures
  import GoodBase.CDC, only: [query: 1, query: 2]
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{CDC, Repo, ServiceAccounts, Spending, TestEnv}
  alias GoodBase.CDC.Triggers
  alias GoodBase.CDC.Triggers.{ActionJob, Dispatch, Rules, Service}
  alias PgFlow.Worker.Bootstrap

  defmodule Suggest do
    def cdc_schema, do: %{"id" => :integer}
    def cdc_authorized?(_, %{"id" => id}), do: id > 0
  end

  defmodule Adapter do
    @behaviour GoodBase.CDC.Triggers.ActionAdapter
    def validate(Suggest, %{"id" => :integer}, []), do: :ok
    def request(Suggest, %{"id" => id}, %{max_retries: 0}), do: {:ok, Process.get(:request, id)}

    def run(Suggest, _, %{max_retries: 0} = ctx) do
      send(self(), {:action, ctx.payment, ctx.effect_key, Repo.in_transaction?()})
      Process.get(:result, :ok)
    end
  end

  defmodule Provider do
    def authorize(_, _), do: :ok
    def bound(_, _), do: {:ok, %{"tokens" => 10}}

    def send_once(_, _, id) do
      send(Process.get(:recorder, self()), {:provider, id, Repo.in_transaction?()})
      if revoke = Process.get(:revoke), do: revoke.()
      if Process.get(:timeout), do: raise("secret")
      {:confirmed, :suggestion, %{"tokens" => 3}, id}
    end
  end

  setup tags do
    stream = "action_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    rule = [
      version: 1,
      table: "public.tickets",
      operations: [:insert],
      target: {:action, Suggest},
      permission: "files:view",
      input: %{"id" => {:after, "id"}},
      writes: []
    ]

    rule = if tags[:unpaid], do: rule, else: Keyword.put(rule, :spending, "suggest")

    spec = [
      account_column: "account_id",
      key: ["id"],
      operations: [insert: [fields: ["id"], routes: [triggers: [fields: ["id"]]]]]
    ]

    opts = [
      enabled: true,
      stream: stream,
      destinations: [triggers: Triggers],
      tables: %{Rules.marker() => spec, "public.tickets" => spec}
    ]

    TestEnv.put_env_on_exit(:goodbase_cdc, CDC, opts)

    TestEnv.put_env_on_exit(:goodbase_cdc, Triggers,
      enabled: true,
      mode: :live,
      action_adapter: Adapter,
      rules: [triage: rule]
    )

    TestEnv.put_env_on_exit(:goodbase, PgFlow, repo: Repo, jobs: [ActionJob])

    TestEnv.put_env_on_exit(
      :goodbase,
      :extra_permission_features,
      Keyword.put(
        Application.get_env(:goodbase, :extra_permission_features, []),
        :cdc,
        CDC.Permissions
      )
    )

    %{stream: stream, rule: rule, opts: opts}
  end

  test "action definitions require a product adapter and pin the generic job", %{
    opts: opts,
    rule: rule
  } do
    assert :ok = Rules.validate!(opts)
    assert {:job, ActionJob} = Rules.worker(rule)
    assert ActionJob in GoodBase.PgFlow.runtime_opts()[:jobs]
    refute Rules.fingerprint(rule) == Rules.fingerprint(Keyword.delete(rule, :spending))

    Application.put_env(
      :goodbase_cdc,
      Triggers,
      Keyword.delete(Rules.settings(), :action_adapter)
    )

    assert_raise MatchError, fn -> Rules.validate!(opts) end
  end

  describe "bound action" do
    @describetag :logical
    setup :schedule

    @tag :worker
    test "the registered PgFlow worker consumes the scheduled execution", %{ctx: ctx} do
      Sandbox.mode(Repo, {:shared, self()})

      {:ok, workers} =
        PgFlow.start_link(
          repo: Repo,
          cron_backend: :disabled,
          jobs: [ActionJob],
          signal_strategy: :polling
        )

      try do
        assert Enum.any?(1..100, fn _ ->
                 Process.sleep(50)

                 query("SELECT status FROM pgflow.runs WHERE run_id=$1::text::uuid", [ctx.run_id]).rows ==
                   [["completed"]]
               end)

        Dispatch.reconcile()

        assert [["complete"]] =
                 query(
                   "SELECT i.state FROM cdc_trigger_intents i JOIN cdc_trigger_executions e ON e.intent=i.id WHERE e.run_id=$1::text::uuid",
                   [ctx.run_id]
                 ).rows

        assert [["confirmed"]] = query("SELECT state FROM spending_calls").rows
      after
        Supervisor.stop(workers)
      end
    end

    @tag :unpaid
    test "unpaid action runs with spending disabled and ignores forged deliveries", %{ctx: ctx} do
      TestEnv.put_env_on_exit(:goodbase, Spending, enabled: false)
      Dispatch.step(ActionJob, %{ctx | attempt: 2})
      refute_received {:action, _, _, _}
      Dispatch.step(ActionJob, ctx)
      assert_received {:action, :unpaid, _, true}
      refute_received {:provider, _, _}
    end

    test "retry after settlement recovers the call and commits exactly one effect", %{ctx: ctx} do
      Process.put(:result, :retry)
      assert_raise RuntimeError, "CDC step failed", fn -> Dispatch.step(ActionJob, ctx) end
      assert_received {:provider, id, false}
      assert_received {:action, {:confirmed, ^id, :suggestion}, key, true}
      record = Ecto.UUID.generate()
      Process.put(:result, {:ok, record})

      query("UPDATE pgflow.step_tasks SET attempts_count=2 WHERE run_id=$1::text::uuid", [
        ctx.run_id
      ])

      Dispatch.step(ActionJob, %{ctx | attempt: 2})
      Dispatch.step(ActionJob, %{ctx | attempt: 2})
      assert_received {:action, {:existing, ^id}, ^key, true}
      refute_received {:provider, _, _}
      refute_received {:action, _, _, _}

      assert [[1]] =
               query("SELECT count(*) FROM cdc_trigger_effects WHERE effect_key=$1", [
                 Base.decode16!(key)
               ]).rows

      assert [[^record, ^id]] =
               query(
                 "SELECT details->>'record_id',details->>'call_id' FROM cdc_trigger_events WHERE action='action_result' AND details->>'record_id'=$1",
                 [record]
               ).rows

      assert [[10]] =
               query("SELECT count(*) FROM spending_buckets WHERE exposure->>'money'='3'").rows
    end

    @tag :service
    test "service execution bills its own stable principal", %{ctx: ctx, principal: principal} do
      Dispatch.step(ActionJob, ctx)
      assert_received {:provider, id, false}
      assert_received {:action, {:confirmed, ^id, :suggestion}, _, true}

      assert [[^principal, nil]] =
               query("SELECT service_account_id::text,user_id FROM spending_executions").rows
    end

    @tag :service
    test "a service accrues daily usage even before a cap is set", %{
      ctx: ctx,
      principal: id,
      admin: admin
    } do
      Dispatch.step(ActionJob, ctx)
      assert_received {:provider, _, false}

      assert {:ok, 2} =
               Spending.set_policy(
                 admin,
                 "principal/" <> id,
                 1,
                 %{"calls" => 3, "money" => 30},
                 "weekly",
                 window: "weekly"
               )

      key = Date.to_iso8601(Date.utc_today()) <> "/service/" <> id

      assert [["3"]] =
               query("SELECT exposure->>'money' FROM spending_buckets WHERE key=$1", [key]).rows
    end

    @tag :service
    test "a service cap tightened after admission stops a scheduled paid action", %{
      ctx: ctx,
      scope: scope,
      principal: principal
    } do
      {:ok, bot} = ServiceAccounts.fetch(scope, principal)

      {:ok, updated} =
        ServiceAccounts.update(scope, principal, %{daily_usd_cents: 0},
          lock_version: bot.lock_version,
          reason: "stop spending"
        )

      assert updated.generation == bot.generation
      Dispatch.step(ActionJob, ctx)
      refute_received {:provider, _, _}

      assert [["budget_exhausted"]] =
               query("SELECT outcome FROM cdc_trigger_executions WHERE run_id=$1::text::uuid", [
                 ctx.run_id
               ]).rows
    end

    @tag :service
    test "a service cap stays daily when its principal control is monthly", %{
      ctx: ctx,
      scope: scope,
      principal: principal,
      admin: admin
    } do
      monthly = %{"calls" => 3, "money" => 30}

      assert {:ok, 2} =
               Spending.set_policy(admin, "principal/" <> principal, 1, monthly, "monthly",
                 window: "monthly"
               )

      {:ok, bot} = ServiceAccounts.fetch(scope, principal)

      {:ok, _} =
        ServiceAccounts.update(scope, principal, %{daily_usd_cents: 0},
          lock_version: bot.lock_version,
          reason: "stop spending"
        )

      Dispatch.step(ActionJob, ctx)
      refute_received {:provider, _, _}

      assert [["budget_exhausted"]] =
               query("SELECT outcome FROM cdc_trigger_executions WHERE run_id=$1::text::uuid", [
                 ctx.run_id
               ]).rows
    end

    test "admission pause drains scheduled paid actions", %{ctx: ctx} do
      TestEnv.merge_keyword_env(:goodbase_cdc, Triggers, paused: true)
      assert :disabled = Dispatch.once()
      Dispatch.step(ActionJob, ctx)
      assert_received {:provider, id, false}
      assert_received {:action, {:confirmed, ^id, _}, _, true}
    end

    test "revocation during an ambiguous send keeps the execution under investigation", %{
      ctx: ctx,
      scope: scope,
      grant: grant
    } do
      Process.put(:revoke, fn -> assert {:ok, _} = Triggers.revoke(scope, grant) end)
      Process.put(:timeout, true)
      Dispatch.step(ActionJob, ctx)
      assert_received {:provider, _, false}
      refute_received {:action, _, _, _}
      assert [["uncertain"]] = query("SELECT state FROM spending_calls").rows
      assert [["investigate"]] = outcomes(ctx.run_id)
    end

    test "revocation during confirmation blocks local writes and retains the charge for review",
         %{ctx: ctx, scope: scope, grant: grant} do
      Process.put(:revoke, fn -> assert {:ok, _} = Triggers.revoke(scope, grant) end)
      Dispatch.step(ActionJob, ctx)
      assert_received {:provider, _, false}
      refute_received {:action, _, _, _}
      assert [["confirmed"]] = query("SELECT state FROM spending_calls").rows
      assert [["investigate"]] = outcomes(ctx.run_id)
    end

    @tag :service
    test "replay under a new service execution cannot silently discard a previous charge", %{
      ctx: ctx,
      scope: scope
    } do
      Process.put(:result, :retry)
      assert_raise RuntimeError, "CDC step failed", fn -> Dispatch.step(ActionJob, ctx) end
      assert_received {:provider, _, false}
      query("UPDATE pgflow.runs SET status='failed' WHERE run_id=$1::text::uuid", [ctx.run_id])
      Dispatch.reconcile()

      [[intent]] =
        query(
          "SELECT i.id::text FROM cdc_trigger_intents i JOIN cdc_trigger_executions e ON e.intent=i.id WHERE i.state='dead' AND e.run_id=$1::text::uuid",
          [ctx.run_id]
        ).rows

      assert {:ok, ^intent} = Triggers.Access.replay(scope, intent)
      assert [{:ok, run}] = Dispatch.once()
      Dispatch.step(ActionJob, context(run, false))
      refute_received {:provider, _, _}

      assert [["investigate"]] =
               query(
                 "SELECT outcome FROM cdc_trigger_executions WHERE attempt=2 AND run_id=$1::text::uuid",
                 [run]
               ).rows
    end

    @tag :service
    test "a changed request after a charge requires review without resending", %{ctx: ctx} do
      Process.put(:result, :retry)
      assert_raise RuntimeError, "CDC step failed", fn -> Dispatch.step(ActionJob, ctx) end
      assert_received {:provider, _, false}
      Process.put(:request, 8)
      Dispatch.step(ActionJob, ctx)
      refute_received {:provider, _, _}
      assert [["investigate"]] = outcomes(ctx.run_id)
    end

    for price <- [10_000_000, 10_000_001] do
      @tag service: true, price: price
      test "one cent daily ceiling with maximum #{price}", %{
        ctx: ctx,
        scope: scope,
        principal: principal,
        price: price
      } do
        {:ok, bot} = ServiceAccounts.fetch(scope, principal)

        {:ok, _} =
          ServiceAccounts.update(scope, principal, %{daily_usd_cents: 1},
            lock_version: bot.lock_version,
            reason: "one cent"
          )

        Dispatch.step(ActionJob, ctx)

        if price == 10_000_000 do
          assert_received {:provider, _, false}
        else
          refute_received {:provider, _, _}
          assert [["budget_exhausted"]] = outcomes(ctx.run_id)
        end
      end
    end

    test "ambiguous send retains the maximum and stops retries", %{ctx: ctx} do
      Process.put(:timeout, true)
      Dispatch.step(ActionJob, ctx)
      Dispatch.step(ActionJob, ctx)
      assert_received {:provider, _, false}
      refute_received {:provider, _, _}
      refute_received {:action, _, _, _}

      assert [["uncertain", "10"]] =
               query("SELECT state,units->>'money' FROM spending_calls").rows

      assert [["investigate"]] =
               query("SELECT outcome FROM cdc_trigger_executions WHERE run_id=$1::text::uuid", [
                 ctx.run_id
               ]).rows
    end

    test "unrelated profile change preserves a single paid effect", %{scope: scope, grant: grant} do
      [[intent]] =
        query("SELECT id::text FROM cdc_trigger_intents WHERE grant_id=$1::text::uuid", [grant]).rows

      assert {:ok, root} = Spending.open(scope, "suggest", intent, ActionJob)
      assert {:ok, {:reserved, call}} = Spending.Gate.reserve(scope, root, "one", 7)

      Repo.insert!(%GoodBase.AccountProfiles.Override{
        account_id: scope.account.id,
        key: "usage.api",
        value: %{"value" => 10}
      })

      assert {:ok, {sending, _}} = Spending.Gate.claim(scope, call, 7)
      assert sending.category == "agent"
      assert Repo.aggregate(Spending.Call, :count) == 1
    end

    test "revocation between reservation and claim blocks the send", %{scope: scope, grant: grant} do
      [[intent]] =
        query("SELECT id::text FROM cdc_trigger_intents WHERE grant_id=$1::text::uuid", [grant]).rows

      assert {:error, :forbidden} = Spending.open(scope, "suggest", intent)
      assert {:ok, root} = Spending.open(scope, "suggest", intent, ActionJob)
      assert {:ok, {:reserved, call}} = Spending.Gate.reserve(scope, root, "one", 7)
      assert {:ok, _} = Triggers.revoke(scope, grant)
      assert {:error, :forbidden} = Spending.Gate.claim(scope, call, 7)
      refute_received {:provider, _, _}
    end

    if (System.get_env("MIX_TEST_PARTITION") || "") =~ ~r/^_action_race_[0-9]+$/ do
      @tag :committed
      test "CDC and a direct operation race for the same account allowance", %{
        scope: scope,
        ctx: ctx
      } do
        {:ok, root} = Spending.open(scope, "direct", Ecto.UUID.generate())
        parent = self()

        tasks =
          for fun <- [
                fn -> Dispatch.step(ActionJob, ctx) end,
                fn -> Spending.call(scope, root, "direct", 7) end
              ] do
            Task.async(fn ->
              Sandbox.unboxed_run(Repo, fn ->
                Process.put(:recorder, parent)
                send(parent, :ready)

                receive do
                  :go -> fun.()
                end
              end)
            end)
          end

        for _ <- tasks, do: assert_receive(:ready, 3000)
        for task <- tasks, do: send(task.pid, :go)
        [_, direct] = Task.await_many(tasks)
        assert_received {:provider, _, false}
        refute_received {:provider, _, _}

        assert [["confirmed", "3"]] =
                 query("SELECT state,units->>'money' FROM spending_calls").rows

        assert [["1", "3"]] =
                 query(
                   "SELECT exposure->>'calls', exposure->>'money' FROM spending_buckets WHERE key LIKE $1",
                   ["%/account/" <> scope.account.id]
                 ).rows

        case direct do
          {:ok, :suggestion, _} ->
            assert [["budget_exhausted"]] =
                     query(
                       "SELECT outcome FROM cdc_trigger_executions WHERE run_id=$1::text::uuid",
                       [ctx.run_id]
                     ).rows

          {:error, :daily_limit, _} ->
            assert [[1]] =
                     query(
                       "SELECT count(*) FROM cdc_trigger_effects f JOIN cdc_trigger_executions e ON e.intent=f.intent WHERE e.run_id=$1::text::uuid",
                       [ctx.run_id]
                     ).rows
        end
      end
    end

    test "installation stop blocks a scheduled action", %{ctx: ctx, admin: admin} do
      assert {:ok, 2} = Spending.pause(admin, "installation", 1, true, "stop")
      assert_raise RuntimeError, "CDC step failed", fn -> Dispatch.step(ActionJob, ctx) end
      refute_received {:provider, _, _}
      assert [[nil]] = outcomes(ctx.run_id)
      assert {:ok, 3} = Spending.pause(admin, "installation", 2, false, "resume")
      Dispatch.step(ActionJob, ctx)
      assert_received {:provider, _, false}
    end
  end

  defp outcomes(run_id) do
    query("SELECT outcome FROM cdc_trigger_executions WHERE run_id=$1::text::uuid", [run_id]).rows
  end

  defp schedule(%{stream: stream, rule: rule} = tags) do
    Sandbox.unboxed_run(Repo, fn ->
      query("SELECT pg_create_logical_replication_slot($1,'pgoutput')", [stream])
    end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> query("SELECT pg_drop_replication_slot($1)", [stream]) end)
    end)

    :ok = Sandbox.checkout(Repo, sandbox: !tags[:committed])
    {:ok, _} = Bootstrap.prepare(Repo, ActionJob.__pgflow_definition__())
    %{account: a, user: u} = member_with_template_role("owner")
    scope = account_scope_fixture(u, a)
    {delegate, principal} = delegate(scope, tags[:service])
    admin = controls(a.id, principal, tags[:price] || 10)

    query("INSERT INTO cdc_streams(stream,source,initial_point) VALUES ($1,$2,'0/1')", [
      stream,
      %{"slot" => stream}
    ])

    query("INSERT INTO cdc_trigger_versions VALUES ('triage',1,$1)", [Rules.fingerprint(rule)])
    assert {:ok, grant} = Triggers.grant(scope, "triage", delegate)
    query("UPDATE cdc_trigger_grants SET boundary='0/2' WHERE id=$1::text::uuid", [grant])
    query("INSERT INTO cdc_receipts(stream,lsn,shape) VALUES ($1,'0/3',$2)", [stream, <<0>>])

    change = %{
      stream: stream,
      account_id: a.id,
      lsn: "0/3",
      change_index: 0,
      operation: :insert,
      table: rule[:table],
      occurred_at: DateTime.utc_now()
    }

    {:ok, bytes} =
      Repo.transaction(fn -> Triggers.capture(change, [fields: ["id"]], %{"id" => 7}, %{}) end)

    assert bytes > 0
    assert [{:ok, run}] = Dispatch.once()

    %{
      ctx: context(run, tags[:worker]),
      admin: admin,
      principal: principal,
      scope: scope,
      grant: grant
    }
  end

  defp context(run, worker) do
    [[id]] =
      query("SELECT id::text FROM cdc_trigger_executions WHERE run_id=$1::text::uuid", [run]).rows

    unless worker do
      query(
        "UPDATE pgflow.step_tasks SET status='started', started_at=now(),attempts_count=1 WHERE run_id=$1::text::uuid",
        [run]
      )
    end

    %PgFlow.Context{
      repo: Repo,
      run_id: run,
      step_slug: hd(ActionJob.__pgflow_definition__().steps).slug,
      attempt: 1,
      task_index: 0,
      flow_input: %{"execution_id" => id}
    }
  end

  defp delegate(scope, true) do
    TestEnv.put_env_on_exit(:goodbase, ServiceAccounts,
      safe_permissions: ["files:view"],
      resolvers: [cdc: Service]
    )

    TestEnv.put_env_on_exit(:goodbase_cdc, Service, [Suggest])
    {:ok, bot} = ServiceAccounts.create(scope, %{name: "Classifier", purpose: "triage"})

    {:ok, bot} =
      ServiceAccounts.replace_permissions(scope, bot.id, ["files:view"],
        lock_version: bot.lock_version,
        reason: "review"
      )

    {{:service_account, bot.id, bot.generation}, bot.id}
  end

  defp delegate(scope, _), do: {{:membership, scope.account_user.id}, scope.user.id}

  defp controls(account, principal, price) do
    admin = user_scope_fixture(superadmin_fixture())
    limits = %{"money" => price, "calls" => 1}

    op = %{
      adapter: Provider,
      category: "agent",
      authority: ActionJob,
      rule: "triage",
      permission: "files:view",
      provider: "fake",
      project: "demo",
      sku: "tiny",
      version: "v1",
      policy: %{classification: "public", redaction: "strict", tools: []},
      timeout: 10,
      maximum: %{"tokens" => 10},
      price_ceiling: price,
      lifetime: limits,
      lines: %{
        "tokens" => %{
          "rate" => 1,
          "increment" => 1,
          "minimum" => if(price == 10, do: 0, else: price),
          "block" => 1
        }
      },
      starts: 0,
      ends: 4_000_000_000,
      secret: :crypto.strong_rand_bytes(32)
    }

    TestEnv.put_env_on_exit(:goodbase, Spending,
      enabled: true,
      operations: %{"suggest" => op, "direct" => %{op | authority: nil, rule: nil}}
    )

    for key <- [
          "installation",
          "account/" <> account,
          "principal/" <> principal,
          "operation/" <> account <> "/suggest",
          "operation/" <> account <> "/direct",
          "rule/" <> account <> "/triage",
          "provider/fake",
          "sku/tiny"
        ] do
      daily =
        if key == "account/" <> account,
          do: %{"calls" => 1, "money" => price * 2},
          else: %{"calls" => 3, "money" => price * 3}

      assert {:ok, 1} = Spending.set_policy(admin, key, 0, daily, "test")
    end

    admin
  end
end
