defmodule GoodBase.Runtime.ObservationTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime.{Generation, Identity, Observation}
  alias GoodBase.Runtime.Observation.{Cuts, Store}
  alias Phoenix.LiveView.Socket

  @app Path.expand("../../../../..", __DIR__)
  @window %{"window" => true, "grace_ms" => 0}
  @tag_value Base.url_encode64(<<17::128>>, padding: false)
  @target %{
    "tab" => @tag_value,
    "event" => "save",
    "view" => "GoodBaseWeb.AccountSettingsLive",
    "key" => "trial-01",
    "grace_ms" => 0
  }

  setup context do
    clock = :atomics.new(1, [])

    opts =
      if context[:clock],
        do: [store: [clock: fn -> :atomics.get(clock, 1) end]],
        else: Map.get(context, :options, [])

    spec =
      {Generation, identity: [{Identity, app_dir: @app}], observation: Observation.children(opts)}

    start_supervised!(spec)
    {:ok, identity} = Identity.current()

    ctx = %{
      identity: identity,
      profile: :dev_local,
      grants: MapSet.new(["observation.v1"]),
      principal: :in_vm,
      deadline_ms: System.monotonic_time(:millisecond) + 1000
    }

    %{ctx: ctx, spec: spec, clock: clock}
  end

  defp call(ctx, op, p) do
    operation = "observe." <> op
    assert {:ok, normalized} = Observation.normalize(operation, p)
    assert {:ok, data, gaps} = Observation.handle(ctx, operation, normalized)
    assert Observation.valid?(operation, data)
    assert Jason.decode!(Jason.encode!(data)) == data
    assert byte_size(Jason.encode!(data)) < 65_536 - 1024
    {data, gaps}
  end

  defp data(ctx, op, p \\ %{}), do: elem(call(ctx, op, p), 0)
  defp ref(session), do: Map.take(session, ["observation_id"])

  defp point,
    do:
      :telemetry.execute([:goodbase, :audit, :logged], %{}, %{action: "account.settings_updated"})

  defp eventually(fun, attempts \\ 100) do
    case fun.() do
      false when attempts > 0 ->
        receive do
        after
          2 -> eventually(fun, attempts - 1)
        end

      false ->
        flunk("recorder did not advance")

      value ->
        value
    end
  end

  defp committed(n) do
    eventually(fn -> match?(%{latest_seq: seq} when seq >= n, Store.checkpoint()) end)
  end

  defp sealed(ctx, id) do
    eventually(fn ->
      s = data(ctx, "get", id)
      s["state"] == "sealed" and s
    end)
  end

  test "independent concurrent windows share IDs, freeze separately and support revision reads",
       %{ctx: ctx} do
    [first, second] =
      1..2
      |> Enum.map(fn _ -> Task.async(fn -> ref(data(ctx, "start", @window)) end) end)
      |> Task.await_many()

    refute first == second
    point()
    committed(1)
    assert data(ctx, "stop", first)["state"] == "draining"
    assert data(ctx, "get", second)["state"] == "open"
    point()
    committed(2)
    data(ctx, "stop", second)
    a = sealed(ctx, first)
    b = sealed(ctx, second)
    assert a["bounds"]["through_seq"] == "1"
    assert b["bounds"]["through_seq"] == "2"
    assert data(ctx, "stop", first) == a
    assert {:ok, cut} = Observation.context(ctx)
    assert {:ok, pin} = Cuts.sealed_cut(cut, a["observation_id"], a["revision"])
    assert pin.id == a["revision"]
    assert [event] = data(ctx, "events", first)["events"]
    assert [^event, %{"seq" => "2"}] = data(ctx, "events", second)["events"]
    assert %{"active" => 0, "sessions" => 2} = data(ctx, "status")["occupancy"]
    assert_schedule_capacity_released()
  end

  defp assert_schedule_capacity_released do
    {:ok, handle} = Store.ingress()

    refs =
      for _ <- 1..64 do
        assert {:ok, _, ref} = Store.schedule(handle.epoch, 60_000_000, 0)
        ref
      end

    for ref <- refs, do: assert(:ok = Store.cancel(ref))
  end

  defp mount do
    socket = %Socket{
      view: GoodBaseWeb.AccountSettingsLive,
      transport_pid: self(),
      root_pid: self(),
      private: %{connect_params: %{"_gb_tab" => @tag_value, "_mounts" => 0}}
    }

    meta = %{socket: socket, params: %{}, uri: nil, session: %{}}
    :telemetry.span([:phoenix, :live_view, :mount], meta, fn -> {:ok, meta} end)
    socket
  end

  defp event(socket, name) do
    meta = %{socket: socket, event: name, params: %{"secret" => "canary"}}
    :telemetry.span([:phoenix, :live_view, :handle_event], meta, fn -> {point(), meta} end)
  end

  test "real mount and emitter claim exactly one save and paginate the retained root", %{ctx: ctx} do
    socket = mount()
    start = data(ctx, "start", @target)
    assert start["match"] == "armed"

    assert {:error, :target_busy} =
             Observation.handle(ctx, "observe.start", Map.delete(@target, "key"))

    id = ref(start)
    pending = data(ctx, "events", id)
    assert pending["events"] == []
    event(socket, "validate")
    event(socket, "save")
    event(socket, "save")
    committed(11)
    data(ctx, "stop", id)
    session = sealed(ctx, id)
    assert data(ctx, "start", @target) == session
    assert session["match"] == "claimed"
    assert data(ctx, "events", Map.put(id, "snapshot", pending["snapshot"])) == pending
    p = Map.put(id, "limit", 2)
    {page, gaps} = call(ctx, "events", p)
    assert [%{"code" => "row_limit"}] = gaps
    assert [start, audit] = page["events"]
    assert start["event_id"] == session["root_event_id"]
    assert start["attrs"]["event"] == "save"
    assert audit["parent_span_id"] == start["span_id"]
    assert [terminal] = data(ctx, "events", Map.put(p, "cursor", page["next_cursor"]))["events"]
    assert terminal["span_id"] == start["span_id"]
    refute Jason.encode!(page) =~ @tag_value
    refute Jason.encode!(page) =~ "canary"
    recent = data(ctx, "recent", %{"since_ms" => 5000, "root" => session["root_id"]})
    assert recent["events"] == [start, audit, terminal]
    assert recent["coverage"]["state"] == "unknown"
    refute Observation.valid?("observe.events", Map.put(page, "tag", @tag_value))
    refute Observation.valid?("observe.events", put_in(page, ["coverage", "trace"], "surprise"))

    refute Observation.valid?("observe.events", %{
             page
             | "events" => [put_in(start, ["attrs", "event"], "canary")]
           })
  end

  test "admission rejects stale, unauthorized and expired controls before mutation", %{ctx: ctx} do
    for bad <- [
          %{ctx | grants: MapSet.new()},
          %{ctx | principal: :external},
          %{ctx | profile: :production}
        ] do
      assert {:error, :access_denied} = Observation.handle(bad, "observe.start", @window)
    end

    assert {:error, :timeout} =
             Observation.context(%{ctx | deadline_ms: System.monotonic_time(:millisecond)})

    assert {:error, :stale_instance} = Observation.context(put_in(ctx.identity.runtime_id, "old"))
    assert data(ctx, "status")["occupancy"]["sessions"] == 0
    id = ref(data(ctx, "start", @window))
    other = %{ctx | principal: :same_uid}

    for op <- ~w(observe.get observe.stop observe.events) do
      assert {:error, :observation_expired_or_unknown} = Observation.handle(other, op, id)
    end

    assert data(ctx, "get", id)["state"] == "open"
  end

  test "parameter grammar, key conflicts and no mutation on rejected selectors", %{ctx: ctx} do
    for invalid <- [
          %{},
          %{"window" => false},
          Map.put(@target, "window", true),
          %{window: true},
          %{@target | "tab" => "bad"},
          Map.put(@window, "ttl_ms", 999),
          Map.put(@window, "grace_ms", 5001),
          Map.put(@window, "key", String.duplicate("x", 65)),
          Map.put(@window, "secret", 1)
        ] do
      assert {:error, _} = Observation.handle(ctx, "observe.start", invalid)
    end

    assert {:error, :invalid_limit} = Observation.normalize("observe.recent", %{"since_ms" => 0})

    assert {:error, :invalid_cursor} =
             Observation.normalize("observe.recent", %{
               "since_ms" => 1,
               "cursor" => "abc",
               "snapshot" => "def"
             })

    assert data(ctx, "status")["occupancy"]["sessions"] == 0
    p = Map.put(@window, "key", "test")
    assert data(ctx, "start", p) == data(ctx, "start", Map.put(p, "ttl_ms", 120_000))

    assert {:error, :key_conflict} =
             Observation.handle(ctx, "observe.start", Map.put(p, "ttl_ms", 1000))
  end

  @tag options: [repo: nil, store: [max_count: 2]]
  test "recent binds principal and window, distinguishes replay from eviction", %{ctx: ctx} do
    point()
    point()
    committed(2)
    p = %{"since_ms" => 5000, "limit" => 1}
    page = data(ctx, "recent", p)
    assert page["events"] |> hd() |> Map.fetch!("seq") == "1"
    assert data(ctx, "recent", Map.put(p, "snapshot", page["snapshot"])) == page
    cursor = Map.put(p, "cursor", page["next_cursor"])

    assert {:error, :invalid_cursor} =
             Observation.handle(%{ctx | principal: :same_uid}, "observe.recent", cursor)

    assert {:error, :invalid_cursor} =
             Observation.handle(ctx, "observe.recent", %{cursor | "since_ms" => 1})

    point()
    committed(3)
    assert {:error, :snapshot_evicted} = Observation.handle(ctx, "observe.recent", cursor)
    assert data(ctx, "recent", p)["missing"] == ["1", "1"]
  end

  test "disconnect before claim is target_lost and a later mount cannot replace the target", %{
    ctx: ctx
  } do
    owner = self()

    view =
      start_supervised!(
        {Task,
         fn ->
           mount()
           send(owner, :mounted)

           receive do
             :disconnect -> :ok
           end
         end}
      )

    assert_receive :mounted
    id = ref(data(ctx, "start", @target))
    monitor = Process.monitor(view)
    send(view, :disconnect)
    assert_receive {:DOWN, ^monitor, :process, ^view, :normal}
    assert data(ctx, "get", id)["match"] == "target_lost"
    event(mount(), "save")
    data(ctx, "stop", id)
    assert sealed(ctx, id)["match"] == "target_lost"
    assert data(ctx, "events", id)["events"] == []
  end

  @tag options: [repo: nil]
  test "saturated writer rejects stop without losing the owner, arm or reservation", %{ctx: ctx} do
    socket = mount()
    id = ref(data(ctx, "start", @target))
    writer = Process.whereis(Store)
    :sys.suspend(writer)

    try do
      for _ <- 1..4, do: assert({:error, :timeout} = Store.checkpoint(1))
      assert {:error, :busy} = Observation.handle(ctx, "observe.start", @target)
      assert {:error, :busy} = Observation.handle(ctx, "observe.stop", id)
      event(socket, "save")
    after
      :sys.resume(writer)
    end

    committed(5)
    assert data(ctx, "stop", id)["match"] == "claimed"
    assert sealed(ctx, id)["bounds"]["stop_seq"] == "5"
  end

  @tag :clock
  test "late housekeeping uses the writer's TTL and grace before releasing schedules", %{
    ctx: ctx,
    clock: clock
  } do
    ctx = %{ctx | deadline_ms: ctx.deadline_ms + 2000}
    id = ref(data(ctx, "start", %{"window" => true, "ttl_ms" => 1000}))
    point()
    committed(1)
    :atomics.put(clock, 1, 1_000_000)
    point()
    committed(2)
    :atomics.put(clock, 1, 1_500_000)
    point()
    committed(3)

    assert %{
             "close_us" => 1_000_000,
             "stop_seq" => "1",
             "seal_us" => 1_500_000,
             "through_seq" => "2"
           } = sealed(ctx, id)["bounds"]

    assert [%{"late" => false}, %{"late" => true}] = data(ctx, "events", id)["events"]
    assert_schedule_capacity_released()
  end

  test "generation replacement invalidates handles and sessions", %{ctx: ctx, spec: spec} do
    snapshot = data(ctx, "recent", %{"since_ms" => 5000})["snapshot"]
    old = data(ctx, "start", @window)
    stop_supervised!(Generation)
    assert {:error, :disabled} = Observation.context(ctx)
    start_supervised!(spec)
    {:ok, identity} = Identity.current()
    assert {:error, :stale_instance} = Observation.context(ctx)

    assert {:error, :recorder_restarted} =
             Observation.handle(%{ctx | identity: identity}, "observe.recent", %{
               "since_ms" => 5000,
               "snapshot" => snapshot
             })

    assert {:error, :recorder_restarted} =
             Observation.handle(%{ctx | identity: identity}, "observe.get", ref(old))
  end
end
