defmodule GoodBase.Runtime.Production.IncidentServiceTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.Accounts.Account
  alias GoodBase.Repo
  alias GoodBase.Runtime.Fixtures
  alias GoodBase.Runtime.Observation.Emitter.Context
  alias GoodBase.Runtime.Production.Access.Lease

  alias GoodBase.Runtime.Production.{
    Audit,
    EventBuffer,
    IncidentService,
    OperationDrops,
    Policy,
    TenantGrant
  }

  alias GoodBase.Runtime.Production.Audit.Event
  alias GoodBase.Runtime.Production.EventBuffer.Admission
  alias GoodBase.Runtime.Production.IncidentService.Cursor
  alias GoodBase.Runtime.Production.Storage.{AccessEvent, Incident, IncidentLink, PolicyPin}

  @form {"GoodBaseWeb.AccountUserFormComponent", "save"}
  @invite %{
    "status" => "complete",
    "name" => "members.invite",
    "revision" => 1,
    "build_id" => "build-42",
    "duration_us" => 5,
    "outcome" => "success",
    "completed_at" => "2026-12-24T08:00:00.123456Z"
  }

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
        update = %{rule | id: "update", action: "update", link: :off}
        %{account | rules: [rule, update, %{rule | id: "member", action: "members.add"}]}
      end

    form = if tags[:invite], do: %{@form => "members.add"}, else: %{}

    accounts =
      for account <- accounts do
        aliases =
          Map.merge(form, %{{"Settings", "save"} => "save", {"Settings", "update"} => "update"})

        capture? = tags[:invite] == true and account.id == f.trigger.account_id
        units = if capture?, do: ["members.add"], else: []
        Map.merge(account, %{aliases: aliases, capture_units: units})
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
    runtime = f.trigger.runtime_id

    sources = %{
      pin: fn -> pin end,
      ledger_ready: &Audit.ready/0,
      account: fn id -> %Account{id: id, status: :active} end
    }

    %{buffer: buffer, service: server} =
      Fixtures.start_production!(policy,
        runtime_id: runtime,
        sources: sources,
        grace_ms: Map.get(tags, :grace, 0),
        links: tags[:links],
        release_id: "release-1",
        collector: false
      )

    {:ok, binding} = EventBuffer.bind(buffer, b.id)

    [other, p] = f.principals

    grant = fn principal, op ->
      until = DateTime.add(now, 600)
      window = %{issued_at: DateTime.add(now, -60), until: until}
      principal = %{principal | expires_at: until, window: window}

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
      sources: sources,
      buffer: buffer,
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
    binding = %{c.binding | anchor_us: c.binding.anchor_us + offset * 1_000_000}
    frame = %{root: Context.id("root_"), span: Context.id("sp_"), emitter: Context.id("em_")}
    trigger = Context.id("ev_")
    source = {:live_view, "Settings", action}
    measurements = %{total_time: native(120), query_time: native(100)}
    query = %{type: :ecto_sql_query, repo: Repo, query: "SELECT canary", result: {:ok, "canary"}}
    stop = {source, :stop, 1_000_000, trigger}

    for {input, n} <- [
          {{source, :start, nil, nil}, 1},
          {{:query, measurements, query}, 2},
          {stop, 3}
        ],
        do: assert(:ok = Fixtures.record(binding, Map.put(frame, :seq, n), input))

    assert :ok = Fixtures.record(binding, Map.put(frame, :seq, 3), stop)
    assert {:error, :not_found} = EventBuffer.list(c.buffer, c.list)
    trigger
  end

  defp native(us), do: System.convert_time_unit(us, :microsecond, :native)

  defp stage_invite(c, invite, offset \\ -1) do
    {component, action} = @form
    binding = %{c.binding | anchor_us: c.binding.anchor_us + offset * 1_000_000}
    frame = %{root: Context.id("root_"), span: Context.id("sp_"), emitter: Context.id("em_")}
    source = {:live_component, component, action}

    for {input, n, detail} <- [
          {{source, :start, nil, nil}, 1, nil},
          {{source, :stop, 1_000_000, nil}, 2, invite}
        ],
        do: assert(:ok = Fixtures.record(binding, Map.put(frame, :seq, n), input, detail: detail))

    assert {:error, :not_found} = EventBuffer.list(c.buffer, c.list)
  end

  defp invite(completed) do
    %{@invite | "completed_at" => DateTime.to_iso8601(%{completed | microsecond: {0, 6}})}
  end

  defp minute, do: %{DateTime.utc_now(:second) | second: 0}

  defp reader(c), do: GenServer.call(c.server, {:reader, c.list})

  defp dropped?(c, build, window, as_of),
    do:
      OperationDrops.dropped?(
        reader(c).operation_drops,
        c.scope.account_id,
        {{"members.invite", 1}, build},
        window,
        as_of
      )

  defp search_gaps(c, {from, to}, build \\ "build-42") do
    grant = put_in(c.list, [:binding, :operation], :operation_examples)

    args = %{
      "operation" => "members.invite",
      "revision" => "1",
      "build" => build,
      "from" => DateTime.to_iso8601(from),
      "to" => DateTime.to_iso8601(to)
    }

    assert {:ok, reply} = IncidentService.read(c.server, grant, args)
    Enum.map(reply.coverage["gaps"], & &1["code"])
  end

  defp eventually(check, tries \\ 100)
  defp eventually(check, 0), do: check.()

  defp eventually(check, tries),
    do: check.() || (Process.sleep(10) && eventually(check, tries - 1))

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

  @tag invite: true
  test "an invitation drop outlives the audit flush, only for its tenant, build and window", c do
    to = minute()
    window = {DateTime.add(to, -60), to}
    stage_invite(c, invite(DateTime.add(to, -30)), 30)

    assert "dropped" in search_gaps(c, window)
    refute "dropped" in search_gaps(c, window, "build-43")
    maintain(c)
    assert {:ok, %{data: %{"suppression" => %{"count" => nil}}}} = list(c)
    assert "dropped" in search_gaps(c, window)

    now = DateTime.utc_now()
    assert dropped?(c, "build-42", window, now)
    refute dropped?(c, "build-43", window, now)
    refute dropped?(c, "build-42", {DateTime.add(to, -120), DateTime.add(to, -60)}, now)
    refute dropped?(c, "build-42", {DateTime.add(to, -60), DateTime.add(to, -30)}, now)
    refute dropped?(c, "build-42", nil, now)
    refute dropped?(c, "build-42", window, DateTime.add(now, -60))

    other = c.foreign.binding.account_id

    refute OperationDrops.dropped?(
             reader(c).operation_drops,
             other,
             {{"members.invite", 1}, "build-42"},
             window,
             now
           )
  end

  @tag invite: true
  test "suppression of another action is not an invitation drop", c do
    stage(c, "update", 30)
    assert {:ok, %{data: %{"suppression" => %{"count" => 1}}}} = list(c)
    assert reader(c).operation_drops == %{}
  end

  @tag invite: true
  test "a drop at the writer keeps its own completion and survives the writer", c do
    to = minute()
    kept = DateTime.add(to, -90)
    lost = DateTime.add(to, -30)
    stage_invite(c, invite(kept))
    stage_invite(c, invite(lost))
    assert {:ok, %{data: %{"suppression" => %{"last_reason" => "cooldown"}}}} = list(c)
    maintain(c)
    stop_supervised!(EventBuffer)

    now = DateTime.utc_now()
    assert dropped?(c, "build-42", {DateTime.add(to, -60), to}, now)
    refute dropped?(c, "build-42", {DateTime.add(to, -120), DateTime.add(to, -60)}, now)
  end

  # The longest grace, so the incident cannot seal before the lease stops.
  @tag invite: true, grace: 5000
  test "lease loss records the pending invitation as dropped", c do
    to = minute()
    stage_invite(c, invite(DateTime.add(to, -30)))
    assert {:ok, %{data: %{"incidents" => []}}} = list(c)
    window = {DateTime.add(to, -60), to}
    refute dropped?(c, "build-42", window, DateTime.utc_now())
    stop_supervised!(Lease)
    # The service can hear of the lease's exit after this process does.
    assert eventually(fn -> dropped?(c, "build-42", window, DateTime.utc_now()) end)
  end

  @tag invite: true, capture_log: true
  test "a failed seal records the invitation as dropped without an audit suppression", c do
    Repo.query!(
      "ALTER TABLE runtime_access_events ADD CONSTRAINT fail_seal CHECK (operation <> 'sealed') NOT VALID"
    )

    to = minute()
    stage_invite(c, invite(DateTime.add(to, -30)))
    assert {:ok, %{data: %{"suppression" => %{"count" => nil}}}} = list(c)
    assert dropped?(c, "build-42", {DateTime.add(to, -60), to}, DateTime.utc_now())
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

    stop_supervised!(EventBuffer)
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

  @tag grace: 5000
  test "lease loss cancels pending work and blocks further staging", c do
    stage(c)
    assert {:ok, %{data: %{"incidents" => []}}} = list(c)
    assert [%{state: :pending}] = Repo.all(Incident)
    stop_supervised!(Lease)

    frame = %{
      root: Context.id("root_"),
      span: Context.id("sp_"),
      emitter: Context.id("em_"),
      seq: 1
    }

    assert {:error, :unbound} =
             Fixtures.record(
               c.binding,
               frame,
               {{:live_view, "Settings", "save"}, :start, nil, nil}
             )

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
    %{bindings: table, slots: slots, node: node} = EventBuffer.source(c.buffer)
    assert :ok == Admission.shed(table, slots, node)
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
    stop_supervised!(EventBuffer)
    common = [policy: c.policy, runtime_id: Context.id("ri_")]
    lease = start_supervised!({Lease, policy: c.policy, sources: c.sources})
    buffer = start_supervised!({EventBuffer, [lease: lease] ++ common})

    replacement =
      start_supervised!(
        {IncidentService,
         common ++
           [
             buffer: buffer,
             lease: lease,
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
          put_in(c.list, [:binding, :user_id], Ecto.UUID.generate())
        ] do
      assert {:error, :invalid_request} = Cursor.open(key, grant, args, now)
    end
  end

  test "stored invite detail and its loss leave detail and page output unchanged", c do
    base = evidence()
    legacy = store(c, "prod-v1", base)
    enriched = store(c, "prod-operation-v1", Map.put(base, "operation", @invite))
    lost = store(c, "prod-operation-v1", base)
    assert Repo.get!(Incident, enriched.id).evidence["operation"] == @invite

    [expected | others] =
      for row <- [legacy, enriched, lost] do
        assert {:ok, reply} = detail(c, row.id)
        refute Jason.encode!(reply) =~ ~r/invite|build-42/
        {public(reply.data), reply.coverage, reply.omitted}
      end

    assert others == [expected, expected]
    assert {:ok, page} = list(c)
    assert [item, item, item] = Enum.map(page.data["incidents"], &public/1)
    refute Jason.encode!(page) =~ ~r/invite|build-42/
  end

  test "unsupported projections and malformed invite evidence are refused", c do
    base = evidence()

    for {projection, evidence} <- [
          {"prod-v1", Map.put(base, "operation", @invite)},
          {"prod-operation-v1", Map.put(base, "operation", nil)},
          {"prod-operation-v1", Map.put(base, "operation", Map.put(@invite, "email", "canary"))},
          {"prod-operation-v1",
           Map.put(base, "operation", %{@invite | "duration_us" => 2_000_000})},
          {"prod-operation-v1", Map.put(base, "note", "canary")},
          {"prod-operation-v1", Map.delete(base, "threshold_us")}
        ] do
      row = store(c, projection, evidence)
      assert {:error, :incompatible_version} = detail(c, row.id)
      assert {:error, :incompatible_version} = list(c)
      Repo.delete!(row)
    end

    row = store(c, "prod-invite-v2", base)
    assert {:error, :incompatible_version} = detail(c, row.id)
    assert {:ok, %{data: %{"incidents" => []}}} = list(c)
  end

  defp public(data), do: Map.drop(data, ~w(incident_id observation_id))

  defp evidence do
    at = DateTime.add(DateTime.utc_now(), -2)
    stamp = DateTime.to_iso8601(at)

    %{
      "revision" => Context.id("rev_"),
      "duration_us" => 1_000_000,
      "threshold_us" => 750_000,
      "db" => %{
        "observed_queries" => 0,
        "timed_queries" => 0,
        "query_time_us" => 0,
        "repeated" => nil
      },
      "coverage" => %{
        "requested" => [stamp, stamp],
        "observed" => [stamp, stamp],
        "observation_end" => true,
        "gaps" => [],
        "sources" => %{"db" => "complete", "liveview" => "complete", "trace" => "disabled"},
        "complete" => true,
        "omitted" => 0,
        "truncated" => false
      },
      "events" => [
        %{
          "event_id" => Context.id("ev_"),
          "seq" => "1",
          "kind" => "lv.event",
          "phase" => "stop",
          "at" => stamp,
          "duration_us" => 1_000_000
        }
      ]
    }
  end

  defp store(c, projection, evidence) do
    "ep_" <> epoch = c.scope.epoch
    [%{"event_id" => trigger, "at" => stamp}] = evidence["events"]
    {:ok, at, 0} = DateTime.from_iso8601(stamp)

    Incident
    |> struct!(c.scope)
    |> Map.merge(%{
      id: Context.id("inc_"),
      generation: Policy.pin(c.policy).generation,
      release_id: "release-1",
      root_id: Context.id("root_"),
      rule_id: "save-v1",
      action: "save",
      observation_id: Context.id("obs_" <> epoch <> "_"),
      trigger_event_id: trigger,
      triggered_at: at,
      expires_at: DateTime.add(at, 600),
      reserved_at: at,
      pending_until: DateTime.add(at, 15),
      reserved_bytes: 49_152,
      projection: projection
    })
    |> Repo.insert!()
    |> Ecto.Changeset.change(
      state: :sealed,
      sealed_at: at,
      reserved_bytes: nil,
      pending_until: nil,
      evidence: evidence,
      encoded_bytes: byte_size(Jason.encode!(evidence))
    )
    |> Repo.update!()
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
