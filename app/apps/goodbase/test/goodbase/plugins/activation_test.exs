defmodule GoodBase.Plugins.ActivationTest do
  use ExUnit.Case, async: false
  import GoodBase.AuthorizationFixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.ActivationPeer
  alias GoodBase.Audit
  alias GoodBase.Hooks.{Context, Dispatcher}
  alias GoodBase.HooksFixtures
  alias GoodBase.HooksFixtures.RecordingDelivery
  alias GoodBase.Plugins.{Activation, Administration, Cache, Lease, Reconciler}
  alias GoodBase.Repo
  alias GoodBase.TestEnv

  @id "acme.loyalty"
  @attrs %{
    contract_id: "v1",
    settings_version: 1,
    settings: %{},
    secret_refs: %{},
    capabilities: ["discount", "award"]
  }
  @behaviour GoodBase.Plugins.ActivationCatalog
  def entries do
    entry = %{
      contract_id: "v1",
      settings_version: 1,
      settings: %{"rate" => %{type: :integer, min: 1, max: 99, default: 10}},
      secret_slots: %{},
      grants: %{},
      dependencies: %{},
      overrides: %{"override" => "example.key"},
      capabilities: ~w(discount award override sweep timeout blocked defaults updated),
      live: ["updated"],
      workers: %{
        "blocked" => %{interval: 60_000, timeout: 1200, callback: __MODULE__},
        "timeout" => %{interval: 60_000, timeout: 300, callback: __MODULE__},
        "sweep" => %{interval: 60_000, timeout: 5000, callback: __MODULE__}
      }
    }

    entries = %{
      @id => entry,
      "other" => %{entry | contract_id: if(Process.get(:upgrade), do: "v2", else: "v1")},
      "secure" => %{entry | secret_slots: %{"token" => true}, grants: %{"award" => ["token"]}}
    }

    Map.drop(entries, Process.get(:omitted, []))
  end

  def ready?(_, _), do: true
  def enabled?, do: true
  def mode, do: :sync

  def deliver(entry) do
    send(self(), {:audit, entry})
    if Process.get(:fail), do: {:error, :failed}, else: :ok
  end

  def fetch(_, _, _, "negative", :verify), do: {:ok, false}
  def fetch(_, _, _, "secret-instead", :verify), do: {:ok, "secret"}

  def fetch(account, "secure", "token", version, mode) do
    if parent = Process.get({:pause, mode}) do
      send(parent, {:preparing, Repo.in_transaction?()})

      receive do
        :continue -> :ok
      end
    end

    if version in [account <> "-secret", account <> "-new"] and not Process.get(:revoked, false),
      do: {:ok, if(mode == :verify, do: :verified, else: "sentinel")},
      else: :error
  end

  def tick("blocked", _, services) do
    services.write.(fn ->
      send(Application.fetch_env!(:goodbase, :tick_test), {:writing, self()})

      receive do
        :finish -> {:ok, :late}
      after
        3000 -> {:ok, :late}
      end
    end)
  end

  def tick("timeout", ctx, _) do
    send(Application.fetch_env!(:goodbase, :tick_test), {:stalled, self(), ctx.fence})

    receive do
      :finish -> :ok
    end
  end

  def tick(key, ctx, services) do
    services.effect.(fn _ ->
      send(Application.fetch_env!(:goodbase, :tick_test), {:tick, key, ctx, services})
    end)

    :ok
  end

  setup do
    Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)

    TestEnv.put_env_on_exit(:goodbase, Activation,
      catalog: __MODULE__,
      secrets: __MODULE__,
      live: ActivationPeer
    )

    TestEnv.put_env_on_exit(:goodbase, :tick_test, self())
    scope = owner()
    TestEnv.put_env_on_exit(:goodbase, Audit, sinks: [__MODULE__])
    %{scope: scope, ctx: Context.account!(scope)}
  end

  defp owner do
    %{account: account, user: user} = member_with_template_role("owner")

    on_exit(fn ->
      if row = Repo.reload(account), do: Repo.delete!(row)
      Repo.delete!(user)
      Reconciler.repair()
    end)

    account_scope_fixture(user, account)
  end

  test "revision, redaction, rollback and orphan cleanup", %{scope: s} do
    Phoenix.PubSub.subscribe(GoodBase.PubSub, "goodbase:plugins")
    assert {:ok, %{revision: 0}} = Activation.disable(s, @id, 0)
    assert {:error, :not_found} = Activation.get(s, "unknown")

    assert {:error, :abort} =
             Repo.transact(fn ->
               assert {:ok, _} = Activation.enable(s, @id, @attrs, 0)
               {:error, :abort}
             end)

    refute_received {:binding_changed, _, _, _}
    Process.put(:fail, true)
    assert {:error, :unavailable} = Activation.enable(s, @id, @attrs, 0)
    Process.delete(:fail)
    assert {:ok, %{revision: 0}} = Activation.get(s, @id)
    refute_received {:binding_changed, _, _, _}
    assert {:ok, row} = Activation.enable(s, @id, @attrs, 0)
    assert_received {:binding_changed, _, @id, 1}
    assert {:ok, ^row} = Activation.enable(s, @id, @attrs, 1)
    refute_received {:binding_changed, _, _, _}
    assert {:error, :stale} = Activation.disable(s, @id, 0)
    assert {:error, :unauthorized} = Activation.list(%{s | impersonator: %{}})
    TestEnv.put_env_on_exit(:goodbase, Activation, [])
    assert {:ok, [%{status: {:blocked, :catalog}}]} = Activation.list(s)
    assert {:ok, %{revision: 2}} = Activation.disable(s, @id, 1)
  end

  test "secrets are scoped, redacted and rotated", %{scope: s, ctx: ctx} do
    attrs = fn version -> %{@attrs | secret_refs: %{"token" => {:replace, version}}} end
    assert {:error, _} = Activation.enable(s, "secure", attrs.("foreign"), 0)
    assert {:error, _} = Activation.enable(s, @id, Map.put(@attrs, :account_id, s.account.id), 0)
    assert {:error, _} = Activation.enable(s, @id, %{@attrs | settings: %{"unknown" => 1}}, 0)
    assert {:ok, row} = Activation.enable(s, "secure", attrs.(s.account.id <> "-secret"), 0)
    assert row.settings == %{"rate" => 10}
    ref = Activation.reference(row)
    assert_received {:audit, %{"action" => "plugin.enabled"} = audit}
    candidate = %{owner: {:plugin, "secure"}, key: "example.award", id: "award"}
    _ = :sys.get_state(Reconciler)
    assert {:ok, [{_, ^ref}]} = Activation.select(s.account.id, [candidate], nil)
    _ = :sys.get_state(Cache)
    cached = :ets.lookup(Cache, Cache.key(row))
    assert cached != []
    refute inspect({audit, row, cached}) =~ "-secret"

    assert {:ok, "sentinel"} =
             Activation.with_effect(ctx, ref, "award", &{:ok, &1.secrets["token"]})

    assert {:ok, %{}} == Activation.with_effect(ctx, ref, "discount", &{:ok, &1.secrets})
    Process.put(:revoked, true)

    assert {:error, {:unavailable, :secret_provider}} =
             Activation.with_effect(ctx, ref, "award", fn _ -> flunk() end)

    Process.delete(:revoked)
    assert {:ok, next} = Activation.configure(s, "secure", attrs.(s.account.id <> "-new"), 1)
    refute next.generation == ref.generation
    assert {:error, :stale_binding} = Activation.validate(ctx, ref, "award")
  end

  test "real port isolates accounts and pins retries to the emitted generation", %{
    scope: s,
    ctx: ctx
  } do
    rt = HooksFixtures.runtime!(activation: {Activation, nil})
    other = Context.account!(owner())
    {:ok, row} = Activation.enable(s, @id, @attrs, 0)

    assert {:error, :unauthorized} =
             Activation.validate(other, Activation.reference(row), "award")

    for {context, expected} <- [{ctx, 900}, {other, 1000}] do
      assert {:ok, %{"total_cents" => ^expected}} =
               Dispatcher.filter(rt, context, "commerce.cart.total", %{
                 "subtotal_cents" => 1000,
                 "total_cents" => 1000
               })
    end

    order = fn result ->
      Repo.transact(fn ->
        :ok =
          Dispatcher.emit(rt, ctx, "commerce.order.completed", %{
            "order_id" => "1",
            "total_cents" => 900
          })

        result
      end)
    end

    order.({:error, :rollback})
    refute_received {:committed, _, _}
    order.({:ok, :done})
    assert_received {:committed, event, [_, target]}
    RecordingDelivery.fail_next_durable()
    assert {:error, :retry} = RecordingDelivery.retry(rt, event, target)
    {:ok, _} = Activation.disable(s, @id, 1)
    {:ok, _} = Activation.enable(s, @id, @attrs, 2)
    assert {:error, :stale_binding} = RecordingDelivery.retry(rt, event, target)
    order.({:ok, :done})
    assert_received {:committed, new, [_, fresh]}
    assert :ok = RecordingDelivery.retry(rt, new, fresh)
    assert_received {:points, _, 9}
  end

  defp race(ids, fun) do
    parent = self()

    tasks =
      for id <- ids do
        Task.async(fn ->
          send(parent, :ready)

          receive do
            :go -> fun.(id)
          end
        end)
      end

    for _ <- tasks, do: assert_receive(:ready, 1000)
    for t <- tasks, do: send(t.pid, :go)
    Enum.sort(Task.await_many(tasks))
  end

  test "first inserts and competing overrides serialize", %{scope: s} do
    assert [{:error, :stale}, {:ok, _}] = race([@id, @id], &Activation.enable(s, &1, @attrs, 0))
    other = owner()

    assert [{:error, :conflict}, {:ok, _}] =
             race(
               [@id, "other"],
               &Activation.enable(other, &1, %{@attrs | capabilities: ["override"]}, 0)
             )
  end

  test "one worker, fenced takeover and cascade", %{scope: s} do
    {:ok, row} = Activation.enable(s, @id, %{@attrs | capabilities: ["sweep"]}, 0)
    assert %{children: 1} = Reconciler.repair()
    assert_receive {:tick, "sweep", %{fence: 1}, services}, 2000
    ref = Activation.reference(row)
    assert {:error, :busy} = Lease.claim(ref, "sweep")

    assert {:error, :busy} =
             Repo.transact(fn ->
               Repo.query!("SET LOCAL TIME ZONE 'Pacific/Auckland'")
               Lease.claim(ref, "sweep")
             end)

    Repo.query!(
      "UPDATE plugin_worker_leases SET expires_at=clock_timestamp() WHERE binding_id=$1",
      [Ecto.UUID.dump!(row.id)]
    )

    assert [{:error, :busy}, {:ok, %{fence: 2} = owner}] =
             race([1, 2], fn _ -> Lease.claim(ref, "sweep") end)

    assert {:error, :stale_binding} = services.effect.(fn _ -> flunk() end)
    assert {:error, :stale_binding} = services.write.(fn -> flunk() end)
    assert {:ok, _} = Lease.renew(owner)
    Process.put(:fail, true)
    assert {:error, :unavailable} = Activation.disable(s, @id, 1)
    Process.delete(:fail)
    assert {:ok, _} = Lease.renew(owner)

    assert {:error, :abort} =
             Repo.transact(fn ->
               {:ok, _} = Activation.disable(s, @id, 1)
               {:error, :abort}
             end)

    assert {:ok, _} = Lease.renew(owner)
    Repo.delete!(s.account)
    assert %{children: 0} = Reconciler.repair()
    assert {:error, :stale_binding} = Lease.release(owner)
  end

  test "membership and owner allowlist are rechecked on the old scope", %{scope: s} do
    assert {:ok, _} =
             GoodBase.Authorization.set_account_permissions(s.account, :custom, ["plugins:view"])

    assert {:ok, _} = Activation.list(s)
    assert {:error, :unauthorized} = Activation.enable(s, @id, @attrs, 0)
    Repo.delete!(s.account_user)
    assert {:error, :unauthorized} = Activation.list(s)
  end

  test "disable waits for local writes but an admitted external call can finish", %{
    scope: s,
    ctx: ctx
  } do
    {:ok, row} = Activation.enable(s, @id, @attrs, 0)
    ref = Activation.reference(row)
    parent = self()

    external =
      Task.async(fn ->
        Activation.with_effect(ctx, ref, "award", fn _ ->
          send(parent, {:started, Repo.in_transaction?()})

          receive do
            :finish -> {:ok, :finished}
          end
        end)
      end)

    assert_receive {:started, false}, 2000

    local =
      Task.async(fn ->
        Repo.transact(fn ->
          :ok = Activation.validate(ctx, ref, "award")
          send(parent, {:locked, backend()})

          receive do
            :finish -> {:ok, :committed}
          end
        end)
      end)

    assert_receive {:locked, blocker}, 2000

    disable =
      Task.async(fn ->
        Repo.checkout(fn ->
          send(parent, {:disabling, backend()})
          Activation.disable(s, @id, 1)
        end)
      end)

    assert_receive {:disabling, waiter}, 2000
    wait_for_block(blocker, waiter, System.monotonic_time(:millisecond) + 2000)
    send(local.pid, :finish)
    assert {:ok, :committed} = Task.await(local)
    assert {:ok, _} = Task.await(disable)

    assert {:error, :stale_binding} =
             Activation.with_effect(ctx, ref, "award", fn _ -> flunk() end)

    assert {:error, :stale_binding} =
             Repo.transact(fn -> Activation.validate(ctx, ref, "award") end)

    send(external.pid, :finish)
    assert {:ok, :finished} = Task.await(external)
  end

  test "settings plugin filters defaults and observes committed settings", %{scope: s, ctx: ctx} do
    alias GoodBase.HooksFixtures.{FakeAdmission, Settings}

    rt =
      HooksFixtures.runtime!(
        sources: [Settings],
        admission: {FakeAdmission, :settings},
        activation: {Activation, nil}
      )

    {:ok, _} = Activation.enable(s, @id, %{@attrs | capabilities: ["defaults", "updated"]}, 0)

    assert {:ok, %{"time_zone" => "Europe/Paris"} = data} =
             Dispatcher.filter(rt, ctx, "accounts.settings.defaults", %{"time_zone" => "UTC"})

    Repo.transact(fn ->
      :ok = Dispatcher.emit(rt, ctx, "accounts.settings.updated", data)
      refute_received {:settings, _}
      {:ok, :done}
    end)

    assert [:ok] = RecordingDelivery.drain(rt)
    assert_received {:settings, ^data}
  end

  test "an isolated node repairs missed hints and never trusts cache through outages", %{scope: s} do
    {:ok, row} = Activation.enable(s, @id, %{@attrs | capabilities: ["sweep", "updated"]}, 0)
    assert %{children: 2} = Reconciler.repair()
    assert_receive {:tick, "sweep", _, services}, 2000
    ref = Activation.reference(row)
    identity = {"accounts.settings.updated", {:plugin, @id}, "updated"}
    {:ok, peer, _} = :peer.start_link(%{connection: :standard_io, args: [~c"+S", ~c"2"]})

    try do
      call = fn m, f, args -> :peer.call(peer, m, f, args, 10_000) end
      :ok = call.(:code, :add_paths, [:code.get_path()])

      assert %{children: 1, degraded: false} =
               call.(ActivationPeer, :boot, [Repo.config(), entries()])

      assert true == call.(Activation, :current?, [ref, identity, nil])
      assert :ok = call.(ActivationPeer, :restart, [GoodBase.PubSub])
      assert :ok = call.(ActivationPeer, :await_subscription, [])
      assert :ok = call.(ActivationPeer, :assert_live, [ref])
      assert {:ok, :owner} = services.write.(fn -> {:ok, :owner} end)
      assert :ok = call.(Supervisor, :terminate_child, [ActivationPeer, Repo])
      assert %{degraded: true, children: 1} = call.(Reconciler, :repair, [])

      assert {:error, {:unavailable, :database}} =
               call.(Activation, :current?, [ref, identity, nil])

      assert {:error, {:unavailable, :database}} = call.(ActivationPeer, :effect, [ref])
      assert {:ok, _} = call.(Supervisor, :restart_child, [ActivationPeer, Repo])
      assert :ok = call.(Application, :put_env, [:goodbase, :peer_entries, %{}])

      assert {:error, {:unavailable, :catalog}} =
               call.(Activation, :current?, [ref, identity, nil])

      assert :ok = call.(Application, :put_env, [:goodbase, :peer_entries, entries()])
      {:ok, _} = Activation.disable(s, @id, 1)
      assert false == call.(Activation, :current?, [ref, identity, nil])
      assert :stopped = call.(ActivationPeer, :hint_and_wait, [ref])
      assert %{children: 0} = call.(Reconciler, :status, [])
    after
      :peer.stop(peer)
    end
  end

  test "suspension pauses the same generation and cache restart rebuilds children", %{
    scope: s,
    ctx: ctx
  } do
    {:ok, row} = Activation.enable(s, @id, %{@attrs | capabilities: ["sweep"]}, 0)
    ref = Activation.reference(row)
    assert %{children: 1} = Reconciler.repair()
    assert_receive {:tick, "sweep", %{fence: fence}, _}, 2000
    monitor = Process.monitor(Process.whereis(Reconciler))
    Process.exit(Process.whereis(Cache), :kill)
    assert_receive {:DOWN, ^monitor, :process, _, _}, 5000
    assert_receive {:tick, "sweep", %{fence: next}, services}, 5000
    assert next > fence
    suspended = Repo.update!(Ecto.Changeset.change(s.account, status: :suspended))
    assert {:error, {:unavailable, :suspended}} = Activation.validate(ctx, ref, "sweep")
    assert {:error, :unauthorized} = Activation.disable(s, @id, 1)
    assert {:error, {:unavailable, :suspended}} = services.effect.(fn _ -> flunk() end)
    assert %{children: 0} = Reconciler.repair()
    Repo.update!(Ecto.Changeset.change(suspended, status: :active))
    assert :ok = Activation.validate(ctx, ref, "sweep")
    assert %{children: 1} = Reconciler.repair()
    generation = row.generation
    assert_receive {:tick, "sweep", %{generation: ^generation}, _}, 2000
  end

  test "incompatible changes, unknown capabilities and forged settings fail closed", %{scope: s} do
    assert {:error, :incompatible} =
             Activation.enable(s, @id, %{@attrs | contract_id: "wrong"}, 0)

    assert {:error, :invalid_state} = Activation.configure(s, @id, @attrs, 0)

    for caps <- [["discount", "discount"], ["nope"], [fn -> :ok end]] do
      assert {:error, %{path: ["capabilities"]}} =
               Activation.enable(s, @id, %{@attrs | capabilities: caps}, 0)
    end

    for value <- [0, 100, :missing, 10.0, "10", fn -> :ok end] do
      assert {:error, %{path: ["settings", "rate"]}} =
               Activation.enable(s, @id, %{@attrs | settings: %{"rate" => value}}, 0)
    end

    {:ok, row} = Activation.enable(s, @id, @attrs, 0)
    assert {:ok, ^row} = Activation.configure(s, @id, %{@attrs | settings: %{"rate" => 10}}, 1)

    assert {:error, :invalid_state} =
             Activation.enable(s, @id, %{@attrs | capabilities: ["award"]}, 1)

    assert {:ok, next} = Activation.configure(s, @id, %{@attrs | capabilities: ["award"]}, 1)
    refute row.generation == next.generation

    assert_received {:audit,
                     %{
                       "action" => "plugin.configured",
                       "metadata" => %{"removed" => ["discount"]}
                     }}
  end

  test "live observations distinguish missing adapters from subscribed children", %{scope: s} do
    TestEnv.put_env_on_exit(:goodbase, Activation, catalog: __MODULE__, live: nil)
    {:ok, row} = Activation.enable(s, @id, %{@attrs | capabilities: ["updated"]}, 0)
    assert %{children: 0} = Reconciler.repair()

    assert {:ok, %{reconciliation: :unavailable, workers: workers}} =
             Administration.diagnostics(s, @id, 1, row.generation)

    assert Enum.any?(workers, &(&1.kind == :live and &1.observed == :missing_adapter))
    TestEnv.put_env_on_exit(:goodbase, Activation, catalog: __MODULE__, live: ActivationPeer)
    assert %{children: 1} = Reconciler.repair()

    assert {:ok, %{reconciliation: :ready, workers: workers}} =
             Administration.diagnostics(s, @id, 1, row.generation)

    assert Enum.any?(workers, &(&1.kind == :live and &1.observed == :started))
  end

  test "timeout cancels the task, releases the lease and restarts with a fresh fence", %{scope: s} do
    event = [:goodbase, :plugins, :worker_failure]
    handler = :telemetry_test.attach_event_handlers(self(), [event])
    {:ok, row} = Activation.enable(s, @id, %{@attrs | capabilities: ["timeout"]}, 0)
    assert_receive {:stalled, pid, fence}, 2000
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 2000
    assert_receive {^event, ^handler, _, _}, 2000

    assert {:ok, %{reconciliation: :degraded, workers: workers}} =
             Administration.diagnostics(s, @id, 1, row.generation)

    assert Enum.any?(workers, &(&1.key == "timeout" and &1.observed == :retrying))
    assert_receive {:stalled, next, higher}, 5000
    assert higher > fence
    send(next, :finish)
    assert {:ok, _} = Activation.disable(s, @id, 1)
    assert %{children: 0} = Reconciler.repair()
  end

  test "disable while the provider prepares a valid secret prevents external admission", %{
    scope: s,
    ctx: ctx
  } do
    parent = self()
    attrs = %{@attrs | secret_refs: %{"token" => {:replace, s.account.id <> "-secret"}}}
    {:ok, row} = Activation.enable(s, "secure", attrs, 0)

    task =
      Task.async(fn ->
        Process.put({:pause, :resolve}, parent)
        Activation.with_effect(ctx, Activation.reference(row), "award", fn _ -> flunk() end)
      end)

    assert_receive {:preparing, false}, 2000
    assert {:ok, _} = Activation.disable(s, "secure", 1)
    send(task.pid, :continue)
    assert {:error, :stale_binding} = Task.await(task)
    keep = %{@attrs | secret_refs: %{"token" => :keep}}
    Process.put(:revoked, true)
    assert {:error, :unavailable} = Activation.enable(s, "secure", keep, 2)
    Process.delete(:revoked)
    assert {:ok, %{revision: 3}} = Activation.enable(s, "secure", keep, 2)
  end

  test "secret versions stay out of query events and logs", %{scope: s} do
    event = [:goodbase, :repo, :query]
    handler = :telemetry_test.attach_event_handlers(self(), [event])
    version = s.account.id <> "-secret"
    attrs = %{@attrs | secret_refs: %{"token" => {:replace, version}}}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = Activation.enable(s, "secure", attrs, 0)
        assert {:ok, _} = Activation.get(s, "secure")
        assert {:ok, _} = Activation.list(s)
      end)

    refute log =~ version
    events = query_events(handler, [])
    assert events != []
    refute inspect(events, limit: :infinity, printable_limit: :infinity) =~ version
  end

  defp query_events(handler, acc) do
    receive do
      {[:goodbase, :repo, :query], ^handler, _, metadata} ->
        query_events(handler, [metadata | acc])
    after
      0 -> acc
    end
  end

  defp backend, do: hd(hd(Repo.query!("SELECT pg_backend_pid()").rows))

  defp wait_for_block(blocker, waiter, deadline) do
    case Repo.query!("SELECT $1::integer = ANY(pg_blocking_pids($2))", [blocker, waiter]).rows do
      [[true]] ->
        :ok

      _ ->
        assert System.monotonic_time(:millisecond) < deadline,
               "expected a blocked database session"

        wait_for_block(blocker, waiter, deadline)
    end
  end

  test "a grant revoked during verification prevents saving", %{scope: s} do
    parent = self()

    task =
      Task.async(fn ->
        Process.put({:pause, :verify}, parent)
        attrs = %{@attrs | secret_refs: %{"token" => {:replace, s.account.id <> "-secret"}}}
        Activation.enable(s, "secure", attrs, 0)
      end)

    assert_receive {:preparing, false}, 2000

    {:ok, _} =
      GoodBase.Authorization.set_account_permissions(s.account, :custom, ["plugins:view"])

    send(task.pid, :continue)
    assert {:error, :unauthorized} = Task.await(task)
    assert {:ok, %{revision: 0}} = Activation.get(s, "secure")
  end

  test "only explicit secret verification succeeds", %{scope: s} do
    for version <- ["negative", "secret-instead"] do
      attrs = %{@attrs | secret_refs: %{"token" => {:replace, version}}}
      assert {:error, :unavailable} = Activation.enable(s, "secure", attrs, 0)
    end

    assert {:ok, %{revision: 0}} = Activation.get(s, "secure")
  end

  test "the final caller check runs under lock and ambient effects are refused", %{
    scope: s,
    ctx: ctx
  } do
    {:ok, row} = Activation.enable(s, @id, @attrs, 0)
    ref = Activation.reference(row)
    effect = fn _ -> flunk() end

    check = fn ->
      assert Repo.in_transaction?()
      {:error, :unauthorized}
    end

    assert {:error, :unauthorized} = Activation.with_effect(ctx, ref, "award", effect, check)

    assert {:error, :invalid_state} =
             Repo.transact(fn -> Activation.with_effect(ctx, ref, "award", effect) end)
  end

  def conflict?(account, keys) do
    assert Repo.in_transaction?()
    account == Process.get(:reserved) and "example.key" in keys
  end

  test "rule and plugin writers observe each other's reservations", %{scope: s} do
    TestEnv.put_env_on_exit(:goodbase, Activation, catalog: __MODULE__, rules: __MODULE__)
    Process.put(:reserved, s.account.id)
    attrs = %{@attrs | capabilities: ["override"]}
    assert {:error, :conflict} = Activation.enable(s, @id, attrs, 0)
    assert {:ok, %{revision: 0}} = Activation.get(s, @id)
    Process.delete(:reserved)
    assert {:ok, _} = Activation.enable(s, @id, attrs, 0)

    assert {:ok, ["example.key"]} =
             Repo.transact(fn ->
               :ok = GoodBase.Authorization.lock_account_for_access(s.account)
               Activation.reservations(s.account.id)
             end)
  end

  test "a missing owner cannot silently remove its guard when another owner remains", %{scope: s} do
    {:ok, _} = Activation.enable(s, @id, @attrs, 0)
    Process.put(:omitted, [@id])
    candidate = %{owner: {:plugin, "other"}, key: "example.check", id: "discount"}
    assert {:error, {:unavailable, :catalog}} = Activation.select(s.account.id, [candidate], nil)
  end

  test "a lease expires even when an unchanged row lock delays admission", %{scope: s} do
    {:ok, row} = Activation.enable(s, @id, %{@attrs | capabilities: ["sweep"]}, 0)
    assert_receive {:tick, "sweep", _, services}, 2000
    id = Ecto.UUID.dump!(row.id)

    Repo.query!(
      "UPDATE plugin_worker_leases SET expires_at=timezone('UTC',clock_timestamp())+interval '1 second' WHERE binding_id=$1",
      [id]
    )

    parent = self()

    {:ok, task} =
      Repo.transact(fn ->
        Repo.query!("SELECT 1 FROM plugin_worker_leases WHERE binding_id=$1 FOR UPDATE", [id])

        task =
          Task.async(fn ->
            Repo.checkout(fn ->
              send(parent, {:waiting, backend()})
              services.write.(fn -> {:ok, :should_never_start} end)
            end)
          end)

        assert_receive {:waiting, pid}, 2000
        wait_for_block(backend(), pid, System.monotonic_time(:millisecond) + 2000)
        contender = Task.async(fn -> Lease.claim(Activation.reference(row), "sweep") end)
        assert {:error, :busy} = Task.await(contender, 750)

        Repo.query!(
          "SELECT pg_sleep(extract(epoch from expires_at - timezone('UTC',clock_timestamp()))::float8 + 0.05) FROM plugin_worker_leases WHERE binding_id=$1",
          [id]
        )

        {:ok, task}
      end)

    assert {:error, :stale_binding} = Task.await(task)
  end

  test "a blocked renewal cannot keep a timed out write alive", %{scope: s} do
    {:ok, row} = Activation.enable(s, @id, %{@attrs | capabilities: ["blocked"]}, 0)
    assert_receive {:writing, pid}, 2000
    ref = Activation.reference(row)
    [{worker, _}] = Registry.lookup(GoodBase.Plugins.Registry, {ref, :worker, "blocked"})
    monitor = Process.monitor(pid)

    assert {:ok, :cancelled} =
             Repo.transact(fn ->
               Repo.query!(
                 "SELECT 1 FROM plugin_worker_leases WHERE binding_id=$1 FOR NO KEY UPDATE",
                 [Ecto.UUID.dump!(row.id)]
               )

               send(worker, :renew)
               wait_for_renewal_block(System.monotonic_time(:millisecond) + 1000)
               assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 2000
               {:ok, :cancelled}
             end)

    assert {:ok, _} = Activation.disable(s, @id, 1)
  end

  defp wait_for_renewal_block(deadline) do
    query =
      "SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pg_backend_pid() = ANY(pg_blocking_pids(pid)))"

    if Repo.query!(query, [], log: false).rows == [[false]] do
      assert System.monotonic_time(:millisecond) < deadline

      receive do
      after
        10 -> wait_for_renewal_block(deadline)
      end
    end
  end

  test "repair follows the composite cursor through an account spanning two pages", %{scope: s} do
    before = Reconciler.repair().blocked
    now = DateTime.utc_now()

    rows =
      for n <- 1..201 do
        %{
          id: Ecto.UUID.generate(),
          account_id: s.account.id,
          plugin_id: "missing.#{n}",
          revision: 1,
          enabled: true,
          contract_id: "v1",
          generation: Ecto.UUID.generate(),
          settings_version: 1,
          settings: %{},
          secret_refs: %{},
          capabilities: ["discount"],
          inserted_at: now,
          updated_at: now
        }
      end

    assert {201, nil} = Repo.insert_all(GoodBase.Plugins.Binding, rows)
    assert Reconciler.repair().blocked == before + 201
  end

  test "an incompatible peer blocks only edits that might take its override", %{scope: s} do
    {:ok, _} = Activation.enable(s, "other", @attrs, 0)
    Process.put(:upgrade, true)
    assert {:ok, _} = Activation.enable(s, @id, @attrs, 0)

    assert {:error, :incompatible} =
             Activation.configure(s, @id, %{@attrs | capabilities: ["override"]}, 1)

    assert {:ok, _} = Activation.configure(s, "other", %{@attrs | contract_id: "v2"}, 1)
    assert {:ok, _} = Activation.configure(s, @id, %{@attrs | capabilities: ["override"]}, 1)
  end

  test "renewal can complete during a local write without permitting takeover", %{scope: s} do
    {:ok, row} = Activation.enable(s, @id, %{@attrs | capabilities: ["sweep"]}, 0)
    assert_receive {:tick, "sweep", _, services}, 2000
    id = Ecto.UUID.dump!(row.id)
    ref = Activation.reference(row)
    [{worker, _}] = Registry.lookup(GoodBase.Plugins.Registry, {ref, :worker, "sweep"})

    assert {:ok, :renewed} =
             services.write.(fn ->
               previous = expiry(id)
               send(worker, :renew)
               await_renewal(id, previous, System.monotonic_time(:millisecond) + 2000)

               assert {:error, :busy} =
                        Task.await(Task.async(fn -> Lease.claim(ref, "sweep") end), 1000)

               {:ok, :renewed}
             end)
  end

  defp expiry(id) do
    [[value]] =
      Repo.query!("SELECT expires_at FROM plugin_worker_leases WHERE binding_id=$1", [id],
        log: false
      ).rows

    value
  end

  defp await_renewal(id, previous, deadline) do
    if expiry(id) == previous do
      assert System.monotonic_time(:millisecond) < deadline

      receive do
      after
        10 -> await_renewal(id, previous, deadline)
      end
    end
  end

  test "a claim cannot stall on an account undergoing configuration", %{scope: s} do
    {:ok, row} = Activation.enable(s, @id, %{@attrs | capabilities: ["sweep"]}, 0)
    assert_receive {:tick, "sweep", _, _}, 2000

    assert {:ok, :done} =
             Repo.transact(fn ->
               :ok = GoodBase.Authorization.lock_account_for_access(s.account)
               assert {:ok, []} = Activation.reservations(s.account.id)
               claim = Task.async(fn -> Lease.claim(Activation.reference(row), "sweep") end)
               assert {:error, {:unavailable, :database}} = Task.await(claim, 2000)
               {:ok, :done}
             end)
  end
end
