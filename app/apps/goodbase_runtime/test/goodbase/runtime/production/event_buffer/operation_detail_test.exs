defmodule GoodBase.Runtime.Production.EventBuffer.OperationDetailTest do
  use ExUnit.Case, async: true

  alias GoodBase.Runtime.Fixtures
  alias GoodBase.Runtime.Production.Access.Lease
  alias GoodBase.Runtime.Production.{EventBuffer, OperationDetail, Policy, TenantGrant}
  alias GoodBase.Runtime.Production.EventBuffer.{Admission, Capture}

  @component "GoodBaseWeb.AccountUserFormComponent"
  @action "members.add"
  @secret "secret-raw-input"
  @invite %{
    "status" => "complete",
    "name" => "members.invite",
    "revision" => 1,
    "build_id" => "build-42",
    "duration_us" => 5,
    "outcome" => "success",
    "completed_at" => "2026-12-24T08:00:00.123456Z"
  }
  @source {:live_component, @component, "save"}

  defp boot(opts \\ []) do
    {scenario, []} =
      Code.eval_file("../../../../fixtures/production/scenario_helper.exs", __DIR__)

    aliases =
      Keyword.get(opts, :aliases, %{
        {@component, "save"} => @action,
        {"GoodBaseWeb.AccountSettingsLive", "save"} => "settings.save"
      })

    rule = %{id: "operation", kind: :slow_liveview, action: @action, threshold_ms: 750}
    [first, second] = scenario.policy[:accounts]
    first = Map.merge(first, %{rules: [rule], aliases: aliases})
    first = Map.merge(first, Keyword.get(opts, :config, %{capture_units: ["members.add"]}))

    {:ok, policy} =
      scenario.policy
      |> Keyword.merge(accounts: [first, second], limits: Keyword.get(opts, :limits, %{}))
      |> Policy.parse()

    pin = Policy.pin(policy)
    time = :atomics.new(1, [])
    runtime = scenario.trigger.runtime_id
    ref = make_ref()

    sources = %{
      pin: fn -> pin end,
      ledger_ready: fn -> :ok end,
      inactive: fn -> [] end
    }

    lease =
      start_supervised!(
        {Lease, policy: policy, sources: sources, clock: fn -> 0 end},
        id: {Lease, ref}
      )

    server =
      start_supervised!(
        {EventBuffer,
         policy: policy,
         lease: lease,
         runtime_id: runtime,
         capacity: Keyword.get(opts, :capacity, 512),
         grace_ms: 500,
         clock: fn -> :atomics.get(time, 1) end,
         utc: fn -> DateTime.add(scenario.now, :atomics.get(time, 1), :microsecond) end},
        id: {EventBuffer, ref}
      )

    # Rows hold their elapsed microseconds. A clock started 1,000 seconds ago keeps
    # that at ten digits, so row sizes repeat.
    %{bindings: table} = EventBuffer.source(server)
    past = System.convert_time_unit(1_000, :second, :native)

    for {{:settings, _} = key, shared} <- :ets.tab2list(table) do
      :ets.insert(table, {key, update_in(shared.ingress.origin_native, &(&1 - past))})
    end

    {:ok, binding} = EventBuffer.bind(server, first.id)
    [principal, _] = scenario.principals

    grant = fn operation ->
      request = %{
        deployment: pin.deployment,
        operation: operation,
        reason: :investigation,
        runtime_id: runtime
      }

      request = TenantGrant.bind(request, principal)
      {:ok, grant} = TenantGrant.read(policy, pin, request, principal, scenario.now)
      grant
    end

    %{
      server: server,
      time: time,
      pin: pin,
      runtime: runtime,
      account: first.id,
      other: second.id,
      lease: lease,
      binding: binding,
      list: grant.(:observations),
      get: grant.(:observation)
    }
  end

  defp id(prefix, n),
    do: prefix <> String.pad_leading(String.downcase(Integer.to_string(n, 16)), 32, "0")

  defp input("start", source), do: {source, :start, nil, nil}
  defp input("stop", source), do: {source, :stop, 940_000, nil}
  defp input("exception", source), do: {source, :exception, 940_000, nil}

  defp input("point", _) do
    metadata = %{
      type: :ecto_sql_query,
      repo: GoodBase.Repo,
      query: "SELECT 1",
      result: {:ok, nil}
    }

    {:query, %{query_time: System.convert_time_unit(10, :microsecond, :native)}, metadata}
  end

  defp stage(c, root, phase, n, invite \\ nil, source \\ @source) do
    Fixtures.record(c.binding, frame(root, n), input(phase, source), detail: invite)
  end

  defp frame(root, n),
    do: %{root: id("root_", root), span: id("sp_", root), emitter: id("em_", 1), seq: n}

  defp save(c, root, invite, source \\ @source) do
    assert :ok = stage(c, root, "start", 1, nil, source)
    assert :ok = stage(c, root, "stop", 2, invite, source)
    cut(c, root)
  end

  defp page(c) do
    assert {:ok, page} = EventBuffer.list(c.server, c.list)
    page
  end

  defp state(c) do
    page(c)
    :sys.get_state(c.server)
  end

  defp cut(c, root) do
    [ring] = Map.values(state(c).rings)
    ring.roots[id("root_", root)]
  end

  # Committed bytes of the start and terminal rows.
  defp sizes do
    c = boot()
    assert :ok = stage(c, 1, "start", 1)
    start = state(c).bytes
    assert :ok = stage(c, 1, "stop", 2)
    {start, state(c).bytes - start}
  end

  defp subscribe(c) do
    request = {:subscribe, c.pin, c.runtime, "release-1", c.lease}
    assert :ok = Capture.request(c.server, request)
  end

  defp captured(c) do
    assert_receive {:incident, ticket, _}
    assert {:ok, terminal} = Capture.request(c.server, {:terminal, ticket})
    terminal
  end

  test "a retained supplement is absent from every history read and covered by the seal" do
    c = boot()
    assert %{detail: @invite, revision: nil} = save(c, 1, @invite)
    :atomics.put(c.time, 1, 500_000)
    assert %{observations: [row], losses: losses} = page = page(c)
    assert losses == %{}
    assert {:ok, detail} = EventBuffer.get(c.server, c.get, row.observation_id, row.revision)

    for value <- [page, detail] do
      refute inspect(value, limit: :infinity) =~ "build-42"
      refute inspect(value, limit: :infinity) =~ "completed_at"
    end

    assert %{detail: @invite, revision: revision} = cut(c, 1)
    assert revision == row.revision
  end

  test "a terminal without a supplement keeps none" do
    c = boot()
    assert %{detail: nil, terminal: %{}} = save(c, 1, nil)
  end

  test "an alias alone keeps no supplement" do
    for opts <- [
          [config: %{}],
          [config: %{capture_units: []}]
        ] do
      c = boot(opts)
      assert %{detail: nil, terminal: %{}} = save(c, 1, @invite)
      assert page(c).losses == %{}
    end
  end

  test "a listed account's units mean nothing in another account" do
    c = boot()
    {:ok, _} = EventBuffer.bind(c.server, c.other)
    %{bindings: table} = EventBuffer.source(c.server)
    event = {@component, "save"}

    assert {"members.invite", 1} =
             table |> Admission.lookup(c.account) |> Admission.captured(event)

    assert table |> Admission.lookup(c.other) |> Admission.captured(event) == nil
  end

  test "only the terminal of a captured unit's event accepts a supplement" do
    c = boot()

    sources = [
      {:live_component, "Other", "save"},
      {:live_component, @component, "validate"},
      # Another aliased event of the same account, which no captured unit names.
      {:live_view, "GoodBaseWeb.AccountSettingsLive", "save"}
    ]

    for {source, root} <- Enum.with_index(sources, 1) do
      assert %{detail: nil, terminal: %{}} = save(c, root, @invite, source)
    end

    assert :ok = stage(c, 9, "start", 1, @invite)
    assert %{detail: nil} = cut(c, 9)
    assert page(c).losses == %{}

    assert :ok = stage(c, 9, "exception", 2, %{"status" => "ambiguous"})
    assert %{detail: %{"status" => "ambiguous"}} = cut(c, 9)
  end

  test "an invalid supplement is lost without losing its terminal" do
    c = boot()

    invalid = [
      Map.put(@invite, "email", @secret),
      %{@invite | "duration_us" => 940_002},
      %{"status" => @secret}
    ]

    for {invite, root} <- Enum.with_index(invalid, 1) do
      assert %{detail: nil, terminal: %{}} = save(c, root, invite)
    end

    assert page(c).losses == %{projection: 3}
    refute inspect(state(c), limit: :infinity) =~ @secret
    :atomics.put(c.time, 1, 500_000)
    assert Enum.sort(Enum.map(page(c).observations, & &1.coverage.dropped)) == [1, 2, 3]
  end

  test "the event limit covers the row reservation plus the supplement" do
    {_, terminal} = sizes()
    # Admission reserves the widest, 19-digit sequence, so a commit can only shrink the
    # row. This committed row has one digit.
    limit = terminal + 18 + OperationDetail.bytes(@invite)
    c = boot(limits: %{event_bytes: limit})
    assert %{detail: @invite} = save(c, 1, @invite)
    assert page(c).losses == %{}

    c = boot(limits: %{event_bytes: limit - 1})
    assert %{detail: nil, terminal: %{}} = save(c, 1, @invite)
    assert page(c).losses == %{oversize: 1}
  end

  test "account and node bytes admit an exact fit and shed only the supplement below it" do
    {start, terminal} = sizes()
    limit = start + terminal + OperationDetail.bytes(@invite)

    for key <- [:account_bytes, :node_bytes] do
      c = boot(limits: %{key => limit})
      assert %{detail: @invite} = save(c, 1, @invite)
      assert %{bytes: ^limit, count: 2} = state(c)
      assert page(c).losses == %{}

      c = boot(limits: %{key => limit - 1})
      assert %{detail: nil, terminal: %{}, removed: 0} = save(c, 1, @invite)
      assert %{count: 2, bytes: bytes} = state(c)
      assert bytes == start + terminal
      assert page(c).losses == %{capacity: 1}
    end
  end

  test "later rows shed a sealed supplement before any base row and change its revision" do
    {start, terminal} = sizes()

    for key <- [:account_bytes, :node_bytes] do
      c = boot(limits: %{key => start * 2 + terminal})
      save(c, 1, @invite)
      :atomics.put(c.time, 1, 500_000)
      [row] = page(c).observations
      assert :ok = stage(c, 2, "start", 1)
      assert %{detail: nil, removed: 0} = cut(c, 1)
      assert %{count: 3} = state(c)
      assert page(c).losses == %{eviction: 1}

      assert {:error, :snapshot_changed} =
               EventBuffer.get(c.server, c.get, row.observation_id, row.revision)
    end
  end

  test "a row the node cannot hold leaves retained supplements untouched" do
    c = boot(limits: %{node_roots: 1})
    save(c, 1, @invite)
    assert :ok = stage(c, 2, "start", 1)
    assert %{detail: @invite} = cut(c, 1)
    assert page(c).losses == %{capacity: 1}
  end

  test "evicting the terminal releases its supplement even while the root survives" do
    c = boot(limits: %{account_events: 2})
    save(c, 1, @invite)
    assert :ok = stage(c, 1, "point", 3)
    assert %{detail: @invite, removed: 1} = cut(c, 1)
    assert :ok = stage(c, 1, "point", 4)
    assert %{detail: nil, removed: 2} = cut(c, 1)
    assert %{count: 2, bytes: bytes, rings: rings} = state(c)
    [ring] = Map.values(rings)
    assert bytes == ring.rows |> :queue.to_list() |> Enum.sum_by(&elem(&1, 1).bytes)
    assert page(c).losses == %{eviction: 2}
  end

  test "expiry returns every charged byte" do
    c = boot(limits: %{history_seconds: 1})
    save(c, 1, @invite)
    :atomics.put(c.time, 1, 1_000_000)
    assert %{bytes: 0, count: 0, roots: 0} = state(c)
  end

  test "full ingress rejects the terminal and its supplement as one event" do
    c = boot(capacity: 2)
    :sys.suspend(c.server)

    try do
      assert :ok = stage(c, 1, "start", 1)
      assert :ok = stage(c, 1, "point", 3)
      assert {:error, :ingress_busy} = stage(c, 1, "stop", 4, @invite)
    after
      :sys.resume(c.server)
    end

    assert page(c).losses == %{ingress_busy: 1}
    assert %{detail: nil, terminal: nil} = cut(c, 1)
    assert :ok = stage(c, 1, "stop", 5, @invite)
    assert %{detail: @invite} = cut(c, 1)
  end

  test "a collector trip during insertion removes the staged supplement" do
    c = boot()
    assert :ok = stage(c, 1, "start", 1)
    page(c)
    :sys.suspend(c.server)

    try do
      calls = :counters.new(1, [])

      active? = fn ->
        :counters.add(calls, 1, 1)
        :counters.get(calls, 1) == 1
      end

      assert {:error, :overload} =
               Fixtures.record(c.binding, frame(1, 2), input("stop", @source),
                 active?: active?,
                 detail: @invite
               )
    after
      :sys.resume(c.server)
    end

    assert %{detail: nil, terminal: nil} = cut(c, 1)
    assert page(c).losses == %{overload: 1}
  end

  test "an incident ticket keeps the supplement after the ring evicts it" do
    c = boot(limits: %{account_events: 2})
    subscribe(c)
    save(c, 1, @invite)
    assert :ok = stage(c, 2, "start", 1)
    assert :ok = stage(c, 2, "point", 2)
    assert cut(c, 1) == nil
    assert %{detail: @invite, duration_us: 940_000} = captured(c)
  end

  test "an incident terminal has no invite key without a retained supplement" do
    {start, terminal} = sizes()

    for {limits, invite} <- [
          {%{}, nil},
          {%{account_bytes: start + terminal}, @invite}
        ] do
      c = boot(limits: limits)
      subscribe(c)
      save(c, 1, invite)
      refute Map.has_key?(captured(c), :detail)
    end
  end
end
