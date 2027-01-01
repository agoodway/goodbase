defmodule GoodBase.Runtime.Production.Incidents.CaptureTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.Account
  alias GoodBase.Repo
  alias GoodBase.Runtime.Production.{Incidents, Policy}
  alias GoodBase.Runtime.Production.Incidents.{Admission, Evidence, Rules}
  alias GoodBase.Runtime.Production.Storage.{Incident, IncidentLink, PolicyPin, Quota}

  @form {"GoodBaseWeb.AccountUserFormComponent", "save"}
  @opted_in %{capture_units: ["members.add"], aliases: %{@form => "members.add"}}
  @invite %{
    "status" => "complete",
    "name" => "members.invite",
    "revision" => 1,
    "build_id" => "build-42",
    "duration_us" => 5,
    "outcome" => "success",
    "completed_at" => "2026-12-24T08:00:00.123456Z"
  }

  setup_all do
    {fixture, []} = Code.eval_file("../../../../fixtures/production/scenario_helper.exs", __DIR__)
    %{fixture: fixture}
  end

  setup %{fixture: f} = tags do
    race = Map.get(tags, :race, false)
    :ok = Sandbox.checkout(Repo, sandbox: not race)
    deployment = "test-" <> Ecto.UUID.generate()

    if race do
      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          for schema <- [Incident, Quota, PolicyPin] do
            Repo.delete_all(from(r in schema, where: r.deployment == ^deployment))
          end
        end)
      end)
    else
      ledger()
    end

    [a, b] = f.policy[:accounts]
    [slow] = b.rules
    slow = if tags[:account], do: %{slow | action: "members.add"}, else: slow

    rules = [
      slow,
      %{slow | id: "second"},
      %{kind: :liveview_exception, id: "failure", link: :existing}
    ]

    accounts = [%{a | rules: rules}, Map.merge(%{b | rules: rules}, Map.get(tags, :account, %{}))]

    options =
      Keyword.merge(f.policy,
        deployment: deployment,
        accounts: accounts,
        limits: Map.get(tags, :limits, %{})
      )

    {:ok, policy} = Policy.parse(options)
    Repo.insert!(struct!(PolicyPin, Policy.pin(policy)))

    sources = %{
      account: fn id -> %Account{id: id, status: :active} end,
      ledger_ready: fn -> :ok end
    }

    ctx =
      Incidents.new(policy, f.trigger.runtime_id, sources, &audit_all/1, clock: fn -> f.now end)

    event =
      Map.merge(f.terminal, %{
        account_id: b.id,
        action: slow.action,
        deployment: deployment,
        event_id: f.trigger.trigger_event_id,
        runtime_id: f.trigger.runtime_id,
        observation_id: f.trigger.observation_id,
        root_id: id("root_", 1),
        epoch: id("ep_", 1),
        release_id: "release-v1",
        seq: 88,
        mono_us: 12_000_000
      })

    %{ctx: ctx, e: event, other: a.id, options: options}
  end

  defp ledger do
    Repo.query!("CREATE TEMP TABLE IF NOT EXISTS capture_ledger (event text, incident text)")
    Repo.query!("TRUNCATE pg_temp.capture_ledger")
  end

  defp audit_all(events),
    do: Enum.each(events, fn {event, grant, id} -> audit(event, grant, id) end)

  defp audit(event, %{actor: :system, binding: binding}, id) do
    assert Repo.in_transaction?()
    assert binding.rule_id in ["save-v1", "failure"]

    name =
      case event do
        {:attachment, state} -> Atom.to_string(state)
        transition -> Atom.to_string(transition)
      end

    Repo.query!("INSERT INTO capture_ledger VALUES ($1,$2)", [name, id])
    :ok
  end

  defp failed(ctx, on) do
    %{
      ctx
      | audit: fn events ->
          audit_all(events)
          if Enum.any?(events, &(elem(&1, 0) == on)), do: {:error, :audit_unavailable}, else: :ok
        end
    }
  end

  defp records,
    do: Repo.query!("SELECT event FROM capture_ledger ORDER BY event").rows |> List.flatten()

  defp id(prefix, n), do: prefix <> String.pad_leading(Integer.to_string(n), 32, "0")
  defp later(ctx, seconds), do: %{ctx | clock: fn -> DateTime.add(ctx.clock.(), seconds) end}
  defp next(e), do: %{e | event_id: id("ev_", 9)}

  defp cut(e),
    do: %{
      events: [e],
      revision: id("rev_", 1),
      from_us: e.mono_us - 10_000_000,
      through_us: e.mono_us + 5_000_000,
      ended?: false,
      db: :complete,
      liveview: :complete,
      gaps: []
    }

  defp query(e, n) do
    e
    |> Map.delete(:action)
    |> Map.merge(%{
      kind: :db_query,
      phase: :point,
      event_id: id("ev_", n),
      mono_us: e.mono_us - n,
      seq: n,
      query_time_us: 100
    })
  end

  defp storage(count, bytes) do
    assert [{^count, ^bytes}, {^count, ^bytes}] =
             Repo.all(from(q in Quota, where: q.metric == :storage, select: {q.count, q.bytes}))
  end

  test "closed terminals match once, in order, before rounding", %{ctx: ctx, e: e} do
    for event <- [%{e | duration_us: 749_999}, %{e | duration_us: nil}, %{e | action: "other"}] do
      assert {:error, :no_match} = Incidents.reserve(ctx, event)
    end

    for event <- [
          %{e | kind: :mount},
          %{e | phase: :start},
          %{e | epoch: id("ep_", 2)},
          %{e | account_id: nil},
          Map.put(e, :sql, "canary")
        ] do
      assert {:error, :invalid_trigger} = Incidents.reserve(ctx, event)
    end

    assert {:ok, %{id: "save-v1"}} = Rules.match_rule(ctx.policy, %{e | duration_us: 750_000})
    assert {:ok, %{id: "failure"}} = Rules.match_rule(ctx.policy, %{e | phase: :exception})
    assert records() == []
  end

  test "audit and all state roll back together, uncertain replies replay once", %{ctx: ctx, e: e} do
    assert {:error, :audit_unavailable} = Incidents.reserve(failed(ctx, :reserved), e)
    assert Repo.all(Incident) == []
    assert Repo.all(Quota) == []
    assert records() == []
    assert {:ok, %{id: id, state: :pending} = pending} = Incidents.reserve(ctx, e)
    assert {:ok, ^pending} = Incidents.reserve(ctx, e)
    storage(1, 49_152)

    for transition <- [:sealed, {:attachment, :unavailable}] do
      assert {:error, :audit_unavailable} = Incidents.seal(failed(ctx, transition), id, e, cut(e))
      assert Repo.get!(Incident, id).state == :pending
      assert Repo.all(IncidentLink) == []
      assert records() == ["reserved"]
      storage(1, 49_152)
    end

    assert {:ok, %{id: ^id, state: :sealed} = sealed} = Incidents.seal(ctx, id, e, cut(e))
    assert {:ok, ^sealed} = Incidents.seal(ctx, id, e, %{})
    assert {:ok, ^sealed} = Incidents.reserve(ctx, e)
    row = Repo.get!(Incident, id)
    assert row.expires_at == DateTime.add(e.triggered_at, 86_400)
    assert row.encoded_bytes == byte_size(Jason.encode!(row.evidence))
    storage(1, row.encoded_bytes)
    assert Repo.get!(IncidentLink, id).state == :unavailable
    assert records() == ~w(reserved sealed unavailable)
  end

  @tag limits: %{incident_events: 2}
  test "deduplicates, aggregates before nearest-first trimming and ranks privately", %{
    ctx: ctx,
    e: e
  } do
    ctx = %{ctx | equality_accounts: MapSet.new([e.account_id])}
    queries = for n <- 1..7, do: Map.put(query(e, n), :shape, 1)

    cut = %{
      cut(e)
      | events: [e, e | Enum.reverse(queries)],
        gaps: [:eviction],
        through_us: e.mono_us,
        ended?: true
    }

    {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    assert {:ok, %{state: :sealed}} = Incidents.seal(ctx, id, e, cut)
    evidence = Repo.get!(Incident, id).evidence

    assert %{
             "observed_queries" => 7,
             "query_time_us" => 700,
             "repeated" => [%{"shape" => "q_1", "count" => 7}]
           } = evidence["db"]

    assert [%{"seq" => "1"}, %{"seq" => "8", "event_id" => trigger}] = evidence["events"]
    assert trigger == e.event_id

    assert %{
             "complete" => false,
             "observation_end" => true,
             "omitted" => 6,
             "gaps" => ["event_limit", "eviction"]
           } = evidence["coverage"]
  end

  @tag limits: %{incident_bytes: 1100}
  test "encoded cap preserves trigger and loss markers", %{ctx: ctx, e: e} do
    {:ok, %{id: id}} = Incidents.reserve(ctx, e)

    snapshot = %{
      cut(e)
      | events: [e | Enum.map(1..7, &query(e, &1))],
        from_us: e.mono_us - 10,
        through_us: e.mono_us,
        gaps: [:node_loss]
    }

    assert {:ok, %{state: :sealed}} = Incidents.seal(ctx, id, e, snapshot)
    row = Repo.get!(Incident, id)
    assert row.encoded_bytes <= 1100
    assert List.last(row.evidence["events"])["event_id"] == e.event_id

    assert Enum.sort(row.evidence["coverage"]["gaps"]) ==
             ~w(event_limit missing_follow_on missing_prehistory node_loss)
  end

  @tag account: @opted_in
  test "invite detail and its projection are fixed at reservation and survive replay", %{
    ctx: ctx,
    e: plain
  } do
    e = Map.put(plain, :detail, @invite)
    assert {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    assert Repo.get!(Incident, id).projection == "prod-operation-v1"
    assert {:error, :forbidden} = Incidents.reserve(ctx, plain)
    assert {:error, :forbidden} = Incidents.seal(ctx, id, plain, cut(plain))

    assert {:ok, %{state: :sealed} = sealed} = Incidents.seal(ctx, id, e, cut(e))
    row = Repo.get!(Incident, id)
    assert row.projection == "prod-operation-v1"
    assert row.evidence["operation"] == @invite
    {:ok, legacy, _} = Evidence.build(ctx, %{threshold_ms: 750}, plain, cut(plain))
    assert Map.delete(row.evidence, "operation") == stored(legacy)
    assert row.encoded_bytes == byte_size(Jason.encode!(row.evidence))
    storage(1, row.encoded_bytes)

    changed = put_in(e.detail["outcome"], "failed")
    assert {:ok, ^sealed} = Incidents.seal(ctx, id, changed, cut(changed))
    assert Repo.get!(Incident, id) == row

    assert {:ok, 1} = Incidents.sweep(%{ctx | clock: fn -> row.expires_at end})
    assert Repo.get(Incident, id) == nil
    storage(0, 0)
  end

  @tag account: @opted_in
  test "invite detail that does not fit is lost without trimming the original evidence", %{
    ctx: ctx,
    e: plain
  } do
    rule = %{threshold_ms: 750}
    e = Map.put(plain, :detail, @invite)
    queries = Enum.map(1..7, &query(plain, &1))
    before = %{cut(plain) | events: [plain | queries]}
    cut = %{cut(e) | events: [e | queries]}
    {:ok, _, bytes} = Evidence.build(ctx, rule, plain, before)
    {:ok, full, total} = Evidence.build(ctx, rule, e, cut)
    assert full.operation == @invite

    for limit <- [bytes, total - 1, total] do
      ctx = put_in(ctx.limits.incident_bytes, limit)
      {:ok, original, _} = Evidence.build(ctx, rule, plain, before)
      {:ok, evidence, size} = Evidence.build(ctx, rule, e, cut)
      assert Map.delete(evidence, :operation) == original
      assert is_map_key(evidence, :operation) == (limit == total)
      assert size == byte_size(Jason.encode!(evidence))
      assert size <= limit
    end

    ctx = put_in(ctx.limits.incident_bytes, bytes)
    {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    assert {:ok, %{state: :sealed}} = Incidents.seal(ctx, id, e, cut)
    row = Repo.get!(Incident, id)
    assert row.projection == "prod-operation-v1"
    refute is_map_key(row.evidence, "operation")
    assert length(row.evidence["events"]) == 8
    storage(1, bytes)
  end

  @tag account: @opted_in
  test "invalid invite detail is never stored and cannot arrive on a child", %{
    ctx: ctx,
    e: plain
  } do
    rule = %{threshold_ms: 750}
    {:ok, original, bytes} = Evidence.build(ctx, rule, plain, cut(plain))

    for invite <- [
          nil,
          %{},
          %{"status" => "unknown"},
          %{"status" => "incomplete", "sql" => "canary"},
          %{@invite | "revision" => 0},
          %{@invite | "build_id" => String.duplicate("b", 600)}
        ] do
      e = Map.put(plain, :detail, invite)
      assert {:ok, ^original, ^bytes} = Evidence.build(ctx, rule, e, cut(e))
    end

    child = Map.put(query(plain, 1), :detail, @invite)

    assert :invalid =
             Evidence.build(ctx, rule, plain, %{cut(plain) | events: [plain, child]})
  end

  test "operation detail needs a captured unit and its own action", %{
    ctx: ctx,
    e: plain,
    options: opts
  } do
    e = Map.put(plain, :detail, @invite)
    [a, b] = opts[:accounts]

    added = %{e | action: "members.add"}

    for {account, event, allowed} <- [
          {@opted_in, added, true},
          {@opted_in, %{added | phase: :exception}, true},
          {@opted_in, Map.delete(added, :detail), false},
          {@opted_in, e, false},
          {@opted_in, %{e | action: nil, phase: :exception}, false},
          {%{@opted_in | capture_units: []}, added, false},
          {Map.delete(@opted_in, :capture_units), added, false}
        ] do
      {:ok, policy} = Policy.parse(Keyword.put(opts, :accounts, [a, Map.merge(b, account)]))
      assert Rules.captured?(policy, event) == allowed
    end

    {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    assert {:ok, %{state: :sealed}} = Incidents.seal(ctx, id, e, cut(e))
    row = Repo.get!(Incident, id)
    {:ok, legacy, bytes} = Evidence.build(ctx, %{threshold_ms: 750}, plain, cut(plain))
    assert %{projection: "prod-v1", encoded_bytes: ^bytes} = row
    assert row.evidence == stored(legacy)
  end

  defp stored(evidence), do: evidence |> Jason.encode!() |> Jason.decode!()

  test "foreign, unsafe, missing and inconsistent evidence is abandoned", %{
    ctx: ctx,
    e: e,
    other: other
  } do
    q = query(e, 1)

    bad = [
      [],
      [e, %{q | account_id: other}],
      [e, %{q | runtime_id: id("ri_", 5)}],
      [e, Map.put(q, :sql, "canary")],
      [e, %{q | mono_us: e.mono_us + 5_000_001}],
      [e, q, %{q | seq: 2}],
      [e, Map.put(q, :shape, 1)]
    ]

    for {events, n} <- Enum.with_index(bad) do
      ctx = later(ctx, n * 3600)
      trigger = %{e | event_id: id("ev_", n + 100)}
      events = Enum.map(events, fn event -> if event == e, do: trigger, else: event end)
      {:ok, %{id: id}} = Incidents.reserve(ctx, trigger)

      assert {:ok, %{state: :abandoned}} =
               Incidents.seal(ctx, id, trigger, %{cut(e) | events: events})

      assert Repo.get!(Incident, id).evidence == nil
      storage(0, 0)
    end
  end

  test "active account, locked generation and exact boot rechecked at seal", %{ctx: ctx, e: e} do
    {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    inactive = put_in(ctx.sources.account, fn _ -> nil end)
    assert {:error, :forbidden} = Incidents.seal(inactive, id, e, cut(e))

    assert {:error, :invalid_trigger} =
             Incidents.seal(%{ctx | runtime_id: id("ri_", 3)}, id, e, cut(e))

    Repo.update_all(from(p in PolicyPin, where: p.deployment == ^e.deployment),
      set: [enabled: false]
    )

    assert {:error, :forbidden} = Incidents.seal(ctx, id, e, cut(e))
    assert {:error, :forbidden} = Incidents.reserve(ctx, next(e))
    assert {:ok, 0} = Incidents.sweep(later(ctx, 14))
    assert {:error, :audit_unavailable} = Incidents.sweep(later(failed(ctx, :abandoned), 15))
    assert {:ok, 1} = Incidents.sweep(later(ctx, 15))
    assert Repo.get!(Incident, id).state == :abandoned
    storage(0, 0)
    assert records() == ~w(abandoned reserved)
  end

  @tag limits: %{account_captures_per_hour: 1}
  test "pending limits, cooldown and fixed UTC windows are independent", %{ctx: ctx, e: e} do
    {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    assert {:error, :busy} = Incidents.reserve(ctx, next(e))
    assert {:ok, %{state: :abandoned}} = Incidents.seal(later(ctx, 15), id, e, cut(e))
    assert {:error, :cooldown} = Incidents.reserve(later(ctx, 59), next(e))
    assert {:error, :hourly_limit} = Incidents.reserve(later(ctx, 60), next(e))
    assert {:ok, %{state: :pending}} = Incidents.reserve(later(ctx, 3590), next(e))
  end

  test "a small clock lead preserves the trigger without extending retention", %{ctx: ctx, e: e} do
    now = ctx.clock.()
    assert {:error, :expired} = Incidents.reserve(ctx, %{e | triggered_at: DateTime.add(now, 2)})
    event = %{e | triggered_at: DateTime.add(now, 200, :millisecond)}
    assert {:ok, %{id: id}} = Incidents.reserve(ctx, event)
    assert {:ok, %{state: :sealed}} = Incidents.seal(ctx, id, event, cut(event))
    row = Repo.get!(Incident, id)
    assert DateTime.compare(row.triggered_at, event.triggered_at) == :eq

    assert DateTime.diff(row.expires_at, now, :microsecond) ==
             ctx.limits.retention_seconds * 1_000_000
  end

  test "retention settles multiple tenants and commits a single audit batch", %{
    ctx: ctx,
    e: e,
    other: other
  } do
    assert {:ok, %{id: first}} = Incidents.reserve(ctx, e)
    assert {:ok, %{id: second}} = Incidents.reserve(ctx, %{e | account_id: other})

    audit = fn events ->
      send(self(), {:batch, Enum.map(events, fn {event, _, id} -> {event, id} end)})
      :ok
    end

    assert {:ok, 2} = Incidents.sweep(later(%{ctx | audit: audit}, 15))
    assert_received {:batch, events}
    assert Enum.sort(events) == Enum.sort([{:abandoned, first}, {:abandoned, second}])

    assert Enum.all?(
             Repo.all(from(q in Quota, where: q.metric == :storage)),
             &(&1.count == 0 and &1.bytes == 0)
           )
  end

  test "expiry cascades due links and releases exact capacity after audit recovery", %{
    ctx: ctx,
    e: e
  } do
    ctx = %{ctx | capabilities: %{e.account_id => [:existing]}}
    e = %{e | phase: :exception, action: nil, duration_us: nil}
    {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    assert {:ok, %{state: :sealed}} = Incidents.seal(ctx, id, e, %{cut(e) | db: :unavailable})
    assert %IncidentLink{state: :pending, due_at: due} = Repo.get!(IncidentLink, id)
    row = Repo.get!(Incident, id)
    assert row.sealed_at == due
    assert row.evidence["db"]["observed_queries"] == nil
    at_expiry = %{ctx | clock: fn -> row.expires_at end}
    assert {:error, :expired} = Incidents.reserve(at_expiry, e)
    assert {:error, :audit_unavailable} = Incidents.sweep(failed(at_expiry, :purged))
    storage(1, row.encoded_bytes)

    assert {:error, :sweep_overdue} =
             Incidents.reserve(
               later(at_expiry, 300),
               %{next(e) | triggered_at: row.expires_at}
             )

    assert {:ok, 1} = Incidents.sweep(at_expiry)
    assert {:ok, 0} = Incidents.sweep(at_expiry)
    assert Repo.get(Incident, id) == nil
    assert Repo.get(IncidentLink, id) == nil
    storage(0, 0)
    assert records() == ~w(pending purged reserved sealed)
  end

  @tag limits: %{pending_candidates: 1}
  test "local admission bounds pre-DB slots, cooldowns and per-rule drop buckets", %{
    ctx: ctx,
    e: e,
    other: other
  } do
    state = Admission.new(ctx)
    assert {:ok, token, state} = Admission.offer(state, e, -1000)
    assert {:error, :queue_full, state} = Admission.offer(state, %{e | account_id: other}, -999)
    state = Admission.release(state, token)
    assert {:error, :local_cooldown, state} = Admission.offer(state, next(e), 999)
    assert {:ok, _, state} = Admission.offer(state, next(e), 1000)
    {counts, state} = Admission.drain(state)

    assert counts == %{
             {e.account_id, "save-v1", :local_cooldown} => 1,
             {other, "save-v1", :queue_full} => 1
           }

    assert Admission.drain(state) == {%{}, state}
    assert Repo.all(Quota) == []
  end

  test "removed tenant purge requires a currently pinned replacement policy", %{
    ctx: ctx,
    e: e,
    options: opts,
    other: other
  } do
    {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    {:ok, %{id: keep}} = Incidents.reserve(ctx, %{e | account_id: other})
    assert {:error, :forbidden} = Incidents.purge_removed(ctx, e.account_id)

    {:ok, policy} =
      Policy.parse(Keyword.merge(opts, policy_version: 8, accounts: [hd(opts[:accounts])]))

    replacement = Incidents.new(policy, ctx.runtime_id, ctx.sources, ctx.audit, clock: ctx.clock)
    assert {:error, :forbidden} = Incidents.purge_removed(replacement, e.account_id)

    Repo.update_all(from(p in PolicyPin, where: p.deployment == ^e.deployment),
      set: [generation: 8, digest: replacement.pin.digest]
    )

    assert {:ok, 1} = Incidents.purge_removed(replacement, e.account_id)
    assert Repo.get(Incident, id) == nil
    assert Repo.get!(Incident, keep).state == :pending
  end

  @tag limits: %{account_storage_bytes: 49_152}
  test "existing evidence is never evicted for another full-byte reservation", %{ctx: ctx, e: e} do
    {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    {:ok, %{state: :sealed}} = Incidents.seal(ctx, id, e, cut(e))
    assert {:error, :storage_full} = Incidents.reserve(later(ctx, 60), next(e))
    assert Repo.get!(Incident, id).state == :sealed
  end

  test "database clock and live visibility are independent of the boot", %{ctx: ctx, e: e} do
    ctx = Incidents.new(ctx.policy, ctx.runtime_id, ctx.sources, ctx.audit)
    [[now]] = Repo.query!("SELECT statement_timestamp() AT TIME ZONE 'UTC'").rows
    e = %{e | triggered_at: DateTime.from_naive!(now, "Etc/UTC")}
    {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    assert Repo.all(Incident.visible(e)) == []
    assert {:ok, %{state: :sealed}} = Incidents.seal(ctx, id, e, cut(e))
    assert Repo.one!(Incident.visible(%{e | runtime_id: id("ri_", 9)})).id == id
  end

  @tag limits: %{sweep_batch: 1, incident_bytes: 1}
  test "oversized mandatory evidence abandons and bounded cleanup never releases twice", %{
    ctx: ctx,
    e: e,
    other: other
  } do
    {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    assert {:ok, %{state: :abandoned}} = Incidents.seal(ctx, id, e, cut(e))
    assert {:ok, %{state: :pending}} = Incidents.reserve(ctx, %{e | account_id: other})
    after_ttl = later(ctx, 86_400)
    assert {:ok, 1} = Incidents.sweep(after_ttl)
    assert {:ok, 1} = Incidents.sweep(after_ttl)
    assert {:ok, 0} = Incidents.sweep(after_ttl)
    assert Repo.all(Incident) == []
    counters = Repo.all(from(q in Quota, where: q.metric == :storage))
    assert length(counters) == 3
    assert Enum.all?(counters, &(&1.count == 0 and &1.bytes == 0))
  end

  @tag race: true
  test "a racing reader sees neither evidence nor delivery until the ledger commits", %{
    ctx: ctx,
    e: e
  } do
    ledger()
    [[now]] = Repo.query!("SELECT statement_timestamp() AT TIME ZONE 'UTC'").rows
    e = %{e | triggered_at: DateTime.from_naive!(now, "Etc/UTC")}
    ctx = Incidents.new(ctx.policy, ctx.runtime_id, ctx.sources, ctx.audit)
    {:ok, %{id: id}} = Incidents.reserve(ctx, e)
    parent = self()

    pause = fn events ->
      audit_all(events)

      if Enum.any?(events, &(elem(&1, 0) == {:attachment, :unavailable})) do
        send(parent, :before_commit)
        assert_receive :commit, 5000
      end

      :ok
    end

    task =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)
        ledger()
        Incidents.seal(%{ctx | audit: pause}, id, e, cut(e))
      end)

    assert_receive :before_commit, 5000
    assert Repo.all(Incident.visible(e)) == []
    assert Repo.get(IncidentLink, id) == nil
    send(task.pid, :commit)
    assert {:ok, %{state: :sealed}} = Task.await(task)
    assert Repo.one!(Incident.visible(e)).id == id
    assert Repo.get!(IncidentLink, id).state == :unavailable
  end

  @tag race: true, limits: %{deployment_incidents: 1}
  test "independent connections share one duplicate claim and refuse the racing tenant", %{
    ctx: ctx,
    e: e,
    other: other
  } do
    foreign = %{e | account_id: other, runtime_id: id("ri_", 3)}
    parent = self()

    tasks =
      for event <- [e, e, foreign, foreign] do
        Task.async(fn ->
          :ok = Sandbox.checkout(Repo, sandbox: false)
          ledger()
          send(parent, :ready)
          assert_receive :go, 5000
          result = Incidents.reserve(%{ctx | runtime_id: event.runtime_id}, event)
          {result, records()}
        end)
      end

    for _ <- tasks, do: assert_receive(:ready, 5000)
    for task <- tasks, do: send(task.pid, :go)
    results = Task.await_many(tasks)
    assert ["reserved"] == Enum.flat_map(results, &elem(&1, 1))
    assert [id, id] = for({{:ok, %{id: id}}, _} <- results, do: id)
    assert Enum.count(results, &(&1 == {{:error, :storage_full}, []})) == 2
    assert Repo.get!(Incident, id).state == :pending
    storage(1, 49_152)
  end
end
