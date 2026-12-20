defmodule GoodBase.Runtime.Production.IncidentServiceTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.Account
  alias GoodBase.Repo
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{Audit, History, IncidentService, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.Audit.Event
  alias GoodBase.Runtime.Production.History.Admission
  alias GoodBase.Runtime.Production.IncidentService.Cursor
  alias GoodBase.Runtime.Production.Storage.{AccessEvent, Incident, IncidentLink, PolicyPin}

  defmodule Recovering do
    def wake(_), do: :ok

    def capabilities(_),
      do: if(Process.whereis(__MODULE__), do: [:local_performance], else: :unavailable)

    def statuses(_, ids) do
      send(Process.whereis(__MODULE__), {:lookup, self(), ids})

      receive do
        :finish -> {[:local_performance], Map.new(ids, &{&1, :pending})}
      end
    end
  end

  setup tags do
    :ok = Sandbox.checkout(Repo)
    :ok = Sandbox.mode(Repo, {:shared, self()})
    {f, []} = Code.eval_file("../../../fixtures/production/scenario_helper.exs", __DIR__)
    now = DateTime.utc_now()
    [a, b] = f.policy[:accounts]
    [rule] = b.rules

    accounts =
      for account <- [a, b] do
        [r] = account.readers

        %{
          account
          | readers: [%{r | issued_at: DateTime.add(now, -60), until: DateTime.add(now, 600)}],
            rules: [rule, %{rule | id: "update", action: "update", link: :off}]
        }
      end

    {:ok, policy} =
      Policy.parse(
        Keyword.merge(f.policy,
          accounts: accounts,
          deployment: Ecto.UUID.generate(),
          limits: Map.get(tags, :limits, %{})
        )
      )

    pin = Policy.pin(policy)
    Repo.insert!(struct!(PolicyPin, pin))
    runtime = f.trigger.runtime_id

    sources = %{
      pin: fn -> pin end,
      ledger_ready: &Audit.ready/0,
      account: fn id -> %Account{id: id, status: :active} end
    }

    common = [policy: policy, runtime_id: runtime]
    history = start_supervised!({History, common ++ [grace_ms: Map.get(tags, :grace, 0)]})
    lease = start_supervised!({Lease, policy: policy, account_id: b.id, sources: sources})

    {:ok, binding} =
      History.bind(history, b.id, lease, %{
        {"Settings", "save"} => "save",
        {"Settings", "update"} => "update"
      })

    server =
      start_supervised!(
        {IncidentService,
         common ++
           [
             history: history,
             links: tags[:links],
             leases: %{b.id => lease},
             release_id: "release-1",
             cursor_key: :crypto.strong_rand_bytes(32),
             sources: sources
           ]}
      )

    [other, p] = f.principals

    grant = fn principal, op ->
      principal = %{principal | expires_at: DateTime.add(now, 600)}

      reader =
        TenantGrant.bind(
          %{
            deployment: pin.deployment,
            operation: op,
            reason: :investigation,
            runtime_id: nil
          },
          principal
        )

      {:ok, g} =
        TenantGrant.read(
          policy,
          pin,
          reader,
          principal,
          now
        )

      g
    end

    %{
      server: server,
      policy: policy,
      history: history,
      binding: binding,
      get: grant.(p, :incident),
      list: grant.(p, :incidents),
      foreign: grant.(other, :incident),
      foreign_list: grant.(other, :incidents),
      scope: %{
        deployment: pin.deployment,
        runtime_id: runtime,
        account_id: b.id,
        epoch: binding.epoch
      }
    }
  end

  defp stage(c, action \\ "save", offset \\ -1) do
    root = Context.id("root_")
    context = Map.put(c.scope, :root_id, root)
    span = Context.id("sp_")
    em = Context.id("em_")
    trigger = Context.id("ev_")

    for {phase, n} <- [{"start", 1}, {"point", 2}, {"stop", 3}] do
      event = %{
        "kind" => "lv.event",
        "phase" => phase,
        "evidence" => "root",
        "at" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), offset)),
        "mono_us" => n * 500_000,
        "span_id" => span,
        "root_id" => root,
        "emitter_id" => em,
        "event_id" => if(n == 3, do: trigger, else: Context.id("ev_")),
        "emitter_seq" => Integer.to_string(n),
        "attrs" => %{
          "view" => "Settings",
          "event" => action,
          "connected" => true,
          "assigns" => "canary"
        }
      }

      data =
        case n do
          1 ->
            event

          2 ->
            Map.merge(event, %{
              "kind" => "db.query",
              "evidence" => "scoped",
              "parent_span_id" => span,
              "duration_us" => 120,
              "span_id" => Context.id("sp_"),
              "attrs" => %{
                "operation" => "SELECT",
                "query_us" => 100,
                "result" => "ok",
                "sql" => "canary"
              }
            })

          3 ->
            Map.put(event, "duration_us", 1_000_000)
        end

      producer = fn -> data end
      assert :ok = History.stage(c.binding, context, producer)
      if n == 3, do: assert(:ok == History.stage(c.binding, context, producer))
    end

    assert {:error, :not_found} = History.list(c.history, c.list)
    trigger
  end

  defp list(c, args \\ %{}), do: IncidentService.read(c.server, c.list, args)
  defp detail(c, id), do: IncidentService.read(c.server, c.get, %{"id" => id})

  defp maintain(c) do
    send(c.server, :maintain)
    :sys.get_state(c.server)
    :ok
  end

  test "an excessive clock lead records the suppression in the page and audit", c do
    stage(c, "save", 30)

    assert {:ok, %{data: %{"incidents" => [], "suppression" => %{"last_reason" => "expired"}}}} =
             list(c)

    maintain(c)
    assert %{gap_codes: ["expired"], count: 1} = Repo.get_by!(AccessEvent, operation: :drops)
  end

  @tag links: Recovering
  test "sink recovery after startup enables delivery and blocked reads leave the writer free",
       c do
    Process.register(self(), Recovering)
    stage(c)
    task = Task.async(fn -> list(c) end)
    assert_receive {:lookup, reader, [id]}, 1000
    assert reader == task.pid
    assert Repo.get!(IncidentLink, id).state == :pending
    stage(c, "update")

    assert {:ok, %{data: %{"incidents" => [%{"action" => "update"}]}}} =
             list(c, %{"action" => "update"})

    send(reader, :finish)

    assert {:ok, %{data: %{"incidents" => [%{"attachment" => %{"state" => "pending"}}]}}} =
             Task.await(task)
  end

  test "committed save seals once with transactional ledger, surviving origin loss", c do
    trigger = stage(c)
    stage(c)
    assert {:ok, page} = list(c)
    assert [summary] = page.data["incidents"]
    assert summary["events"] == nil
    assert summary["trigger_event_id"] == trigger
    assert page.data["suppression"]["count"] == 1
    id = summary["incident_id"]
    assert Repo.get!(IncidentLink, id).state == :unavailable
    maintain(c)

    assert Enum.sort(Repo.all(from(e in AccessEvent, select: e.operation))) == [
             :attachment,
             :drops,
             :reserved,
             :sealed
           ]

    stop_supervised!(History)
    stop_supervised!(Lease)
    assert {:ok, reply} = detail(c, id)
    assert reply.data["attachment"] == %{"state" => "unavailable", "occurrence_id" => nil}
    assert reply.data["db"]["query_time_us"] == 100
    assert reply.data["db"]["observed_queries"] == 1
    assert reply.data["db"]["query_samples"] == 1

    assert [%{"seq" => "1"}, %{"seq" => "2"}, %{"seq" => "3", "event_id" => ^trigger}] =
             reply.data["events"]

    assert reply.coverage["scope"] == "production_incident"
    refute reply.coverage["complete"]
    assert %{incident_id: ^id} = Event.summary(:incident, Map.put(reply.summary, :bytes, 1000))
    encoded = Jason.encode!(reply.data)
    refute encoded =~ "canary"
    refute encoded =~ "root_"
    assert {:error, :not_found} = IncidentService.read(c.server, c.foreign, %{"id" => id})
    assert {:error, :not_found} = detail(c, Context.id("inc_"))

    assert {:ok, %{data: %{"incidents" => []}}} =
             IncidentService.read(c.server, c.foreign_list, %{})

    assert {:error, :invalid_request} = list(c, %{"occurrence" => Ecto.UUID.generate()})
  end

  test "pages bind the caller, arguments, watermark and signature", c do
    stage(c)
    stage(c, "update")
    args = %{"limit" => 1}
    assert {:ok, %{next_cursor: token} = first} = list(c, args)
    assert is_binary(token)
    args = Map.put(args, "cursor", token)
    assert {:ok, %{next_cursor: nil} = second} = list(c, args)
    assert first.as_of == second.as_of

    assert [%{"action" => "update", "attachment" => %{"state" => "off"}}] =
             first.data["incidents"]

    assert [%{"action" => "save"}] = second.data["incidents"]

    for bad <- [
          %{args | "cursor" => token <> "x"},
          Map.put(args, "action", "save"),
          %{args | "limit" => 2},
          %{"limit" => "2"},
          %{"unknown" => nil}
        ] do
      assert {:error, :invalid_request} = list(c, bad)
    end

    assert {:error, :invalid_request} = IncidentService.read(c.server, c.foreign_list, args)
  end

  @tag capture_log: true
  test "a ledger failure at seal leaves only a pending reservation", c do
    Repo.query!(
      "ALTER TABLE runtime_access_events ADD CONSTRAINT fail_seal CHECK (operation <> 'sealed') NOT VALID"
    )

    stage(c)
    assert {:ok, %{data: %{"incidents" => []}}} = list(c)
    assert [%{state: :pending, evidence: nil}] = Repo.all(Incident)
    assert [%{operation: :reserved}] = Repo.all(AccessEvent)
    assert Repo.all(IncidentLink) == []
  end

  @tag grace: 500
  test "lease loss cancels pending work and blocks further staging", c do
    stage(c)
    assert {:ok, %{data: %{"incidents" => []}}} = list(c)
    assert [%{state: :pending}] = Repo.all(Incident)
    stop_supervised!(Lease)

    assert {:error, :unbound} =
             History.stage(c.binding, Map.put(c.scope, :root_id, Context.id("root_")), fn ->
               flunk()
             end)

    assert {:ok, %{data: %{"incidents" => []}}} = list(c)
    assert Repo.all(IncidentLink) == []
  end

  test "a queued ticket cannot reserve after an overload trip, even ahead of the cancellation message",
       c do
    :sys.suspend(c.server)

    try do
      stage(c)
      shed(c)
    after
      :sys.resume(c.server)
    end

    assert {:ok, %{data: %{"incidents" => [], "suppression" => %{"last_reason" => "overload"}}}} =
             list(c)

    assert Repo.all(Incident) == []
    stage(c, "update")
    assert {:ok, %{data: %{"incidents" => [%{"action" => "update"}]}}} = list(c)
  end

  @tag grace: 1000
  test "overload frees a reservation in grace without publishing its evidence", c do
    stage(c)
    assert {:ok, %{data: %{"incidents" => []}}} = list(c)
    assert [%{state: :pending}] = Repo.all(Incident)
    shed(c)
    assert {:ok, %{data: %{"incidents" => []}}} = list(c)
    assert [%{state: :abandoned, evidence: nil, reserved_bytes: nil}] = Repo.all(Incident)
    assert Repo.get_by(AccessEvent, operation: :abandoned)
    assert Repo.all(IncidentLink) == []
  end

  defp shed(c) do
    assert :ok == Admission.shed(c.binding.token, Map.put(c.scope, :root_id, Context.id("root_")))
    IncidentService.shed(c.server)
  end

  @tag grace: 100, limits: %{account_events: 1}
  test "eviction during grace preserves the terminal and reports incomplete coverage", c do
    trigger = stage(c)
    stage(c)
    assert {:ok, page} = wait_for_page(c, 100)
    [row] = page.data["incidents"]
    assert {:ok, reply} = detail(c, row["incident_id"])
    assert [%{"event_id" => ^trigger}] = reply.data["events"]
    assert Enum.any?(reply.coverage["gaps"], &(&1["code"] == "eviction"))
  end

  test "a replacement boot reads the original immutable record without the original lease", c do
    stage(c)
    assert {:ok, page} = list(c)
    [summary] = page.data["incidents"]
    id = summary["incident_id"]
    assert {:ok, reply} = detail(c, id)
    stop_supervised!(IncidentService)
    stop_supervised!(Lease)
    stop_supervised!(History)
    common = [policy: c.policy, runtime_id: Context.id("ri_")]
    history = start_supervised!({History, common})

    replacement =
      start_supervised!(
        {IncidentService,
         common ++
           [
             history: history,
             leases: %{},
             release_id: "replacement",
             cursor_key: :crypto.strong_rand_bytes(32)
           ]}
      )

    assert {:ok, fresh} = IncidentService.read(replacement, c.get, %{"id" => id})
    assert fresh.data == reply.data
    assert fresh.data["runtime_id"] == c.scope.runtime_id
    assert fresh.data["release_id"] == "release-1"
  end

  @tag limits: %{retention_seconds: 2}
  test "database expiry hides evidence before maintenance purges it with the link", c do
    stage(c)
    assert {:ok, page} = list(c)
    [summary] = page.data["incidents"]
    id = summary["incident_id"]
    {:ok, expiry, 0} = DateTime.from_iso8601(summary["expires_at"])
    Process.sleep(max(0, DateTime.diff(expiry, DateTime.utc_now(), :millisecond) + 10))
    assert {:error, :not_found} = detail(c, id)
    assert {:ok, %{data: %{"incidents" => []}}} = list(c)
    assert Repo.get(Incident, id)
    maintain(c)
    refute Repo.get(Incident, id)
    refute Repo.get(IncidentLink, id)

    assert Repo.exists?(
             from(e in AccessEvent, where: e.incident_id == ^id and e.operation == :purged)
           )
  end

  test "disabled pin stops collection even while the passive lease is alive", c do
    deployment = c.scope.deployment

    Repo.update_all(from(p in PolicyPin, where: p.deployment == ^deployment),
      set: [enabled: false]
    )

    stage(c)
    assert {:error, :not_found} = list(c)
    assert Repo.all(Incident) == []
    assert Repo.all(AccessEvent) == []
  end

  test "cursor TTL does not slide and a changed policy or identity cannot reuse a page", c do
    key = :crypto.strong_rand_bytes(32)
    now = DateTime.utc_now()
    args = %{"limit" => 1}
    {:ok, page} = Cursor.open(key, c.list, args, now)
    token = Cursor.next(page, %Incident{sealed_at: now, id: Context.id("inc_")}, 1)
    args = Map.put(args, "cursor", token)
    assert {:ok, _} = Cursor.open(key, c.list, args, DateTime.add(now, 59))
    assert {:error, :invalid_request} = Cursor.open(key, c.list, args, DateTime.add(now, 60))

    for grant <- [
          put_in(c.list, [:policy, :generation], 99),
          put_in(c.list, [:binding, :member_id], Ecto.UUID.generate())
        ] do
      assert {:error, :invalid_request} = Cursor.open(key, grant, args, now)
    end
  end

  defp wait_for_page(c, 0), do: list(c)

  defp wait_for_page(c, n) do
    case list(c) do
      {:ok, %{data: %{"incidents" => []}}} ->
        Process.sleep(5)
        wait_for_page(c, n - 1)

      result ->
        result
    end
  end
end
