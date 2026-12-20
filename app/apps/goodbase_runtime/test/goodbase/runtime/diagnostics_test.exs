defmodule GoodBase.Runtime.DiagnosticsTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime.Contract.{Coverage, Frame}
  alias GoodBase.Runtime.Diagnostics
  alias GoodBase.Runtime.Diagnostics.Reducer
  alias GoodBase.Runtime.Diagnostics.Report.{Limits, Projection}
  alias GoodBase.Runtime.Observation.{Cuts, Event, Reader, Store}
  alias GoodBase.Runtime.Observation.Store.TraceSink

  @behaviour TraceSink
  @fixtures Path.expand("../../fixtures", __DIR__)
  @save Jason.decode!(File.read!(Path.join(@fixtures, "events/save.json")))
  @private Jason.decode!(File.read!(Path.join(@fixtures, "events/private.json")))
  @view "GoodBaseWeb.AccountSettingsLive"
  @labels %{
    {"lv.event", "view"} => MapSet.new([@view]),
    {"lv.event", "event", @view} => MapSet.new(["save"]),
    {"lv.render", "view"} => MapSet.new([@view]),
    {"db.query", "repo"} => MapSet.new(["GoodBase.Repo"]),
    {"domain.event", "name"} => MapSet.new(["audit.logged"]),
    {"domain.event", "action"} => MapSet.new(["account.settings_updated"])
  }
  @selected @save["selected"]
  @focus @selected["root_event_id"]
  @terminal Enum.at(@save["events"], 9)["event_id"]
  @anchor ~U[2026-12-13 15:00:00.000000Z]

  @impl TraceSink
  def admit(_, _), do: :ok
  @impl TraceSink
  def fence(_, _, _), do: :ok
  @impl TraceSink
  def acknowledge(_, _), do: :ok

  setup do
    clock = :atomics.new(1, [])
    now = fn -> :atomics.get(clock, 1) end
    start_supervised!({Store, clock: now, trace_sink: __MODULE__})
    {:ok, ingress} = Store.ingress()
    runtime = @save["runtime_id"]

    start_supervised!(
      {Cuts,
       runtime_id: runtime,
       store: Store,
       enabled: [:lv, :db, :render, :domain, :equality],
       now_us: now}
    )

    cut = %{
      runtime_id: runtime,
      principal: "local",
      epoch: ingress.epoch,
      deadline_us: 500_000_000
    }

    ctx = %{
      identity: %{runtime_id: runtime},
      principal: :in_vm,
      profile: :dev_local,
      grants: MapSet.new(["diagnostics.v1"]),
      deadline_ms: System.monotonic_time(:millisecond) + 2000,
      source_index: nil,
      standalone: true,
      observation_context: fn _ -> {:ok, cut} end
    }

    %{ctx: ctx, cut: cut, ingress: ingress, clock: clock}
  end

  defp open(c, selector \\ :window) do
    {:ok, session} =
      Cuts.open(c.cut, %{ttl_ms: 10_000, grace_ms: 0, retry_digest: nil, selector: selector})

    session.cut.observation_id
  end

  defp stage(c, event) do
    key =
      case @private["equality_hex_by_event"][event["event_id"]] do
        nil -> :disabled
        hex -> {:epoch_hmac, Base.decode16!(hex, case: :lower)}
      end

    {:ok, row} = Event.stage(c.cut.epoch, Map.delete(event, "seq"), @labels, key)
    assert :ok = Store.stage(c.ingress, row)
  end

  defp trace(c) do
    t = @private["trace"]

    header = %{
      trace_id: t["trace_id"],
      process_id: t["process_id"],
      definitions: t["definitions"]
    }

    {:ok, row} = Event.trace(c.cut.epoch, Map.delete(t["point"], "seq"), header)
    assert :ok = Store.stage_trace(c.ingress, row, make_ref())
  end

  defp flush(count) do
    send(Store, :drain)
    assert %{pending: 0, latest_seq: ^count} = Store.checkpoint()
  end

  defp seal(c, id) do
    :atomics.put(c.clock, 1, 1_200_000)
    {:ok, _} = Cuts.stop(c.cut, id)
    {:ok, pin} = Cuts.sealed_cut(c.cut, id, nil)
    pin
  end

  defp record(c) do
    id = open(c)
    Enum.each(@save["events"], &stage(c, &1))
    flush(12)
    seal(c, id)
  end

  defp params(pin), do: %{"observation_id" => pin.cut.observation_id, "focus" => @focus}

  defp report(ctx, params) do
    assert {:ok, data, gaps} = Diagnostics.handle(ctx, "diagnose", params)
    assert {:ok, _} = Coverage.project("local_node", gaps)
    assert Diagnostics.valid?("diagnose", data)
    assert {:ok, bytes} = Frame.encode(:response, %{"data" => data})
    assert {:ok, %{"data" => ^data}} = Frame.decode(:response, bytes)
    data
  end

  test "closed input, grants and deadline are checked before lookup", c do
    params = %{"observation_id" => @selected["observation_id"]}
    assert {:ok, %{"limit" => 10} = p} = Diagnostics.normalize("diagnose", params)
    assert {:ok, ^p} = Diagnostics.normalize("diagnose", p)

    for {key, value} <- [
          {"limit", 0},
          {"limit", 51},
          {"revision", "cursor"},
          {"focus", nil},
          {"observation_id", "obs_x"},
          {"raw", true}
        ] do
      assert {:error, :invalid_request} =
               Diagnostics.normalize("diagnose", Map.put(params, key, value))
    end

    for ctx <- [%{c.ctx | grants: MapSet.new()}, %{c.ctx | profile: :production}] do
      assert {:error, :access_denied} = Diagnostics.handle(ctx, "diagnose", params)
    end

    expired = %{c.ctx | deadline_ms: System.monotonic_time(:millisecond)}
    assert {:error, :timeout} = Diagnostics.handle(expired, "diagnose", params)
  end

  test "a claimed cut charges unrelated work but only its own rows reach analysis", c do
    selector = %{view_id: @selected["selector"]["view_id"], view: @view, event: "save"}
    id = open(c, selector)
    claim = %{root_event_id: @focus, root_id: @selected["root_id"], start_us: 1_000_000}
    assert {:ok, ^id} = Cuts.claim(Map.merge(selector, %{epoch: c.cut.epoch, claim: claim}))
    assert {:error, :observation_open} = Reader.read(c.cut, id, nil, 10)
    Enum.each(@save["events"], &stage(c, &1))
    flush(12)
    pin = seal(c, id)

    assert {:ok, %{examined: 12, scan_limit: false, rows: rows, revision: ^pin}} =
             Reader.read(c.cut, id, pin.id, 12)

    assert length(rows) == 7
    assert Enum.all?(rows, &(&1.payload["root_id"] == claim.root_id))
    assert Enum.count(rows, &is_binary(&1.equality)) == 3

    assert {:error, :observation_expired_or_unknown} =
             Reader.read(%{c.cut | principal: "other"}, id, nil, 10)

    data = report(c.ctx, params(pin))
    assert data["revision"] == pin.id
    assert data["renders"] == []
    assert data["metrics"]["db.queries"]["value"] == 4
    assert data["metrics"]["db.total"]["value"] == 70_000
    assert data["metrics"]["live_view.handler"]["value"] == 180_000
    assert data["metrics"]["db.repeat"]["value"] == nil
    refute data["finding_counts"]["db.repeat"]["complete"]
    refute Jason.encode!(data) =~ "fingerprint"
  end

  test "trace rows consume scan budget without becoming window members", c do
    id = open(c)
    trace(c)
    flush(1)
    stage(c, hd(@save["events"]))
    flush(2)
    pin = seal(c, id)

    assert {:ok, %{examined: 1, rows: [], scan_limit: true} = partial} =
             Reader.read(c.cut, id, nil, 1)

    assert {:error, :scan_limit} =
             Projection.build(partial, params(pin), @anchor, standalone: true, equality: false)

    assert {:ok, %{examined: 2, rows: [row]}} = Reader.read(c.cut, id, nil, 2)
    assert row.payload["event_id"] == @focus

    assert {:error, :unknown_focus} =
             Diagnostics.handle(c.ctx, "diagnose", %{params(pin) | "focus" => @terminal})
  end

  test "a single traversal crosses batch boundaries without skipping or recharging rows", c do
    id = open(c)

    for n <- 1..5 do
      for _ <- 1..100, do: trace(c)
      flush(100 * n)
    end

    stage(c, hd(@save["events"]))
    flush(501)
    pin = seal(c, id)

    assert {:ok, %{scan_limit: true, examined: 500, rows: []}} =
             Reader.read(c.cut, id, pin.id, 500)

    assert {:ok, %{scan_limit: false, examined: 501, rows: [member]}} =
             Reader.read(c.cut, id, pin.id, 501)

    assert member.payload["seq"] == "501"
    assert {:error, :timeout} = Reader.check(%{c.cut | deadline_us: 1}, pin)
    stage(c, hd(@save["events"]))
    flush(502)
    assert :ok = Reader.check(c.cut, pin)
  end

  test "empty observations and open spans remain distinguishable", c do
    empty = seal(c, open(c))
    report = report(c.ctx, %{"observation_id" => empty.cut.observation_id})
    assert report["invocations"] == []
    assert report["coverage"]["examined"] == 0

    id = open(c)
    start = Map.put(hd(@save["events"]), "mono_us", 1_200_000)
    stage(c, start)
    flush(1)
    :atomics.put(c.clock, 1, 1_300_000)
    {:ok, _} = Cuts.stop(c.cut, id)
    report = report(c.ctx, %{"observation_id" => id, "focus" => @focus})
    assert report["focus"]["outcome"] == "open"
    assert report["focus"]["duration_us"] == nil
    assert report["metrics"]["db.queries"]["value"] == nil
    assert Enum.any?(report["coverage"]["gaps"], &(&1["code"] == "missing_stop"))
  end

  test "a terminal without its start remains selectable without inferred ownership", c do
    id = open(c)
    stage(c, Enum.at(@save["events"], 3))
    stage(c, Enum.at(@save["events"], 9))
    flush(2)
    pin = seal(c, id)

    assert [%{"missing_start" => true, "event_id" => @terminal}] =
             report(c.ctx, %{"observation_id" => id})["invocations"]

    data = report(c.ctx, %{params(pin) | "focus" => @terminal})
    assert data["focus"]["duration_us"] == 180_000
    assert data["focus"]["db"] == nil
    assert data["unattributed"]["completions"] == 1
    assert data["metrics"]["live_view.handler"]["value"] == nil
    assert data["metrics"]["db.queries"]["value"] == nil
    refute data["finding_counts"]["db.volume"]["complete"]
  end

  test "partial scan returns scoped unknowns, eviction changes the pin and expiry denies lookup",
       c do
    pin = record(c)
    id = pin.cut.observation_id
    assert {:ok, partial} = Reader.read(c.cut, id, nil, 5)

    assert {:ok, data, gaps} =
             Projection.build(partial, Map.put(params(pin), "limit", 10), @anchor,
               standalone: true,
               equality: false
             )

    assert Diagnostics.valid?("diagnose", data)
    assert data["coverage"]["scan_limit"]
    assert data["metrics"]["db.queries"]["value"] == nil
    assert Enum.any?(gaps, &(&1["code"] == "scan_limit"))
    assert :ok = Reader.check(c.cut, pin)
    :atomics.put(c.clock, 1, 300_000_000)
    assert {:error, :snapshot_changed} = Reader.check(c.cut, pin)
    assert {:error, :snapshot_changed} = Reader.read(c.cut, id, pin.id, 10)
    assert {:ok, %{revision: fresh, rows: []}} = Reader.read(c.cut, id, nil, 10)
    assert fresh.missing == {1, 12}
    assert fresh.id != pin.id
    :atomics.put(c.clock, 1, 301_200_000)
    assert {:error, :observation_expired_or_unknown} = Reader.check(c.cut, fresh)

    assert {:error, :observation_expired_or_unknown} =
             Diagnostics.handle(c.ctx, "diagnose", params(pin))
  end

  test "stable ordering, endpoint resolution and exact metrics across clipping", c do
    pin = record(c)
    ctx = %{c.ctx | observation_context: fn _ -> {:ok, Map.put(c.cut, :equality, true)} end}
    p = Map.put(params(pin), "revision", pin.id)
    index = report(ctx, Map.delete(p, "focus"))
    assert [save, _, _] = index["invocations"]
    assert save["event_id"] == @focus
    assert save["statements"] == 3
    data = report(ctx, p)
    assert data == report(ctx, %{p | "focus" => @terminal})
    assert data == report(ctx, %{p | "focus" => @selected["root_id"]})
    assert data["metrics"]["db.repeat"]["value"] == 1
    assert data["focus"]["db"]["queue_us"]["max"] == 32_000
    assert [%{"relation" => "adjacent"}] = data["renders"]
    assert save["finding_ids"] == Enum.map(data["findings"], & &1["id"])
    short = report(ctx, Map.put(p, "limit", 1))
    assert short["metrics"] == data["metrics"]
    assert short["finding_counts"] == data["finding_counts"]
    assert short["findings"] == Enum.take(data["findings"], 1)
    assert short["omitted_findings"] == 2
    assert short["truncated"]
    refute Diagnostics.valid?("diagnose", put_in(data, ["focus", "db", "sql"], "secret"))
    refute Diagnostics.valid?("diagnose", Map.put(data, "private", 1))

    refute Diagnostics.valid?(
             "diagnose",
             Map.update!(data, "findings", fn [h | t] -> [Map.put(h, "id", "secret") | t] end)
           )

    refute Jason.encode!(data) =~ "abababab"
  end

  test "byte pressure preserves counts, top findings and coverage", c do
    pin = record(c)
    {:ok, snapshot} = Reader.read(c.cut, pin.cut.observation_id, pin.id, 100)
    {:ok, raw} = Reducer.reduce(pin, snapshot.rows, @focus)

    many =
      raw |> Map.delete("coverage") |> Map.put("owners", List.duplicate(hd(raw["owners"]), 50))

    many =
      Map.put(many, "coverage", %{"scan_limit" => false, "status" => "partial", "gaps" => []})

    assert {:ok, clipped, gaps} = Limits.fit(many, 50)
    assert clipped["omitted_owners"] > 0
    assert clipped["metrics"] == raw["metrics"]
    assert hd(clipped["findings"]) == hd(raw["findings"])
    assert Enum.any?(gaps, &(&1["code"] == "byte_limit"))
    assert byte_size(Jason.encode!(clipped)) < 65_536
  end

  test "DIAGCLI examples are generated from the same authorized rows", c do
    pin = record(c)
    {:ok, snapshot} = Reader.read(c.cut, pin.cut.observation_id, pin.id, 100)
    cut = %{pin.cut | epoch: @save["epoch"], observation_id: @save["window"]}
    rows = Enum.map(snapshot.rows, &%{&1 | epoch: cut.epoch})
    snapshot = %{snapshot | revision: %{pin | cut: cut, id: @selected["revision"]}, rows: rows}

    for {name, focus, equality} <- [
          {"index", nil, true},
          {"focus", @focus, true},
          {"partial", @focus, false}
        ] do
      assert {:ok, data, _} =
               Projection.build(snapshot, %{"focus" => focus, "limit" => 10}, @anchor,
                 standalone: true,
                 equality: equality
               )

      assert Diagnostics.valid?("diagnose", data)
      path = Path.join(@fixtures, "diagnostics/#{name}.json")
      assert Jason.decode!(File.read!(path)) == data
    end
  end
end
