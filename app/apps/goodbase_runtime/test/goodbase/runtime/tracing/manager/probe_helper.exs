ExUnit.start(assert_receive_timeout: 1_000)
Application.load(:goodbase)
Code.ensure_loaded!(GoodBase.TimeZone)
Code.ensure_loaded!(GoodBase.Accounts)
Code.ensure_loaded!(GoodBase.AccountContext)

defmodule TestLease do
  @moduledoc false
  @behaviour GoodBase.Runtime.Observation.Lease

  def reserve(ctx, r) do
    Agent.get_and_update(__MODULE__, fn s ->
      id = "tr_" <> hex(map_size(s.pages) + 1)

      lease =
        Map.merge(s.clock, %{
          trace_id: id,
          observation_id: r.observation_id,
          runtime_id: ctx.runtime_id,
          token: make_ref(),
          credits: 64,
          expires_us: 30_000_000
        })

      send(s.test, {:reserved, lease})

      page = %{
        owner: ctx.principal,
        header: r.header,
        terminal: nil,
        events: [],
        next_cursor: nil
      }

      {{:ok, lease}, put_in(s, [:pages, id], page)}
    end)
  end

  def activate(lease, us) do
    Agent.get(__MODULE__, fn s ->
      send(s.test, {:activated, lease.token, us})
      s.activation
    end)
  end

  def append(lease, points, deadline) do
    Agent.get_and_update(__MODULE__, fn s ->
      send(s.test, {:append, points, deadline})

      if s.pressure == true do
        {{:error, :sink_backpressure}, s}
      else
        page = s.pages[lease.trace_id]
        rows = Enum.map(points, &event(&1, lease, Jason.decode!(page.header)))
        acks = Enum.map(rows, &ack/1)
        response = acknowledge(s.pressure, acks)
        {response, put_in(s, [:pages, lease.trace_id, :events], page.events ++ rows)}
      end
    end)
  end

  defp acknowledge(:lost_ack, _), do: {:error, :sink_backpressure}
  defp acknowledge(_, acks), do: {:ok, acks}

  defp ack(row),
    do: %{
      trace_seq: row["attrs"]["trace_seq"],
      seq: row["seq"],
      event_id: row["event_id"],
      span_id: row["span_id"]
    }

  defp event(p, lease, h) do
    seq = p.trace_seq
    definition = Enum.find(h["definitions"], &(&1["id"] == p.definition_id))

    %{
      "kind" => "beam.call",
      "phase" => "point",
      "event_id" => "ev_" <> hex(seq),
      "span_id" => "sp_" <> hex(seq),
      "seq" => Integer.to_string(seq),
      "evidence" => "unlinked",
      "at" => DateTime.to_iso8601(DateTime.add(lease.anchor_utc, p.mono_us, :microsecond)),
      "mono_us" => p.mono_us,
      "attrs" => %{
        "trace_seq" => seq,
        "trace_id" => lease.trace_id,
        "definition_id" => p.definition_id,
        "mfa" => definition["mfa"],
        "process_id" => h["process_id"]
      }
    }
  end

  defp hex(n), do: n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(32, "0")

  def finish(lease, terminal) do
    Agent.get_and_update(__MODULE__, fn s ->
      case s.pressure do
        :closing ->
          {{:error, {:closing, terminal.cutoff_us - 1}}, %{s | pressure: :busy}}

        :busy ->
          {{:error, :busy}, %{s | pressure: false}}

        _ ->
          send(s.test, {:finished, terminal})
          {{:ok, terminal}, put_in(s, [:pages, lease.trace_id, :terminal], terminal)}
      end
    end)
  end

  def read(ctx, obs, id, query) do
    Agent.get(__MODULE__, fn s ->
      page = s.pages[id]
      true = ctx.principal == page.owner
      true = obs == Jason.decode!(page.header)["observation_id"]
      offset = if query.cursor, do: String.to_integer(query.cursor), else: 0
      {rows, rest} = Enum.split(Enum.drop(page.events, offset), query.limit)

      {:ok,
       %{
         page
         | events: rows,
           next_cursor: if(rest != [], do: Integer.to_string(offset + query.limit))
       }}
    end)
  end
end

defmodule FaultBackend do
  @moduledoc false
  alias GoodBase.Runtime.Tracing.Backend
  def supported?, do: Agent.get(TestLease, & &1.mode) != :unsupported

  def start(plan) do
    mode = Agent.get(TestLease, & &1.mode)

    case mode do
      :failed ->
        {:error, :tracer_conflict}

      :stale ->
        Backend.start(%{
          plan
          | definitions: Map.new(plan.definitions, fn {k, _} -> {k, <<0::128>>} end)
        })

      :uncertain ->
        fake()

      _ ->
        Backend.start(plan)
    end
  end

  defp fake do
    parent = self()
    token = make_ref()

    {pid, ref} =
      spawn_monitor(fn ->
        send(parent, {Backend, {self(), token}, {:escrow, :fake, self()}})

        receive do
          {^token, :arm} -> :ok
        end
      end)

    {:ok, {pid, token}, ref}
  end

  defdelegate arm(run), to: Backend
  defdelegate stop(run, reason), to: Backend
  defdelegate ack(run, ref, status), to: Backend
  def destroy(:fake), do: :cleanup_unconfirmed
  def destroy(session), do: Backend.destroy(session)
end

defmodule LeaseProbe do
  use ExUnit.Case

  alias GoodBase.Runtime.SourceIndex
  alias GoodBase.Runtime.Tracing.Manager
  alias GoodBase.Runtime.Tracing.Manager.Selector

  @epoch "ep_" <> String.duplicate("a", 32)
  @runtime "ri_" <> String.duplicate("b", 32)
  @obs "obs_" <> String.duplicate("a", 32) <> "_" <> String.duplicate("c", 32)
  @process "pr_" <> String.duplicate("d", 32)
  @view "lv_" <> String.duplicate("e", 32)
  @mfa "GoodBase.TimeZone.normalize_browser/1"
  @plan %{"observation_id" => @obs, "process_id" => @process, "mfas" => [@mfa]}
  @start Map.put(@plan, "request_id", "one")

  setup tags do
    target = start_supervised!({Task, &loop/0})
    root = hd(System.argv())
    build = Path.expand("../../..", Path.dirname(:code.which(GoodBase.TimeZone)))

    index =
      SourceIndex.new(
        repo_root: root,
        build_root: build,
        selected_apps: [:goodbase],
        trusted_apps: [:goodbase]
      )

    clock = %{
      origin_native: System.monotonic_time(),
      epoch: @epoch,
      anchor_utc: ~U[2026-12-13 00:00:00.000000Z]
    }

    state = %{test: self(), clock: clock, pages: %{}, pressure: false, activation: :ok, mode: nil}

    recorder =
      start_supervised!(%{
        id: TestLease,
        start: {Agent, :start_link, [fn -> state end, [name: TestLease]]}
      })

    session = %{
      expires_us: tags[:expires] || 30_000_000,
      cut: %{selector: tags[:selector] || :window, state: :open}
    }

    options = [
      enabled: true,
      name: Manager,
      runtime_id: @runtime,
      index: index,
      sink: TestLease,
      backend: FaultBackend,
      recorder: recorder,
      ingress: fn -> {:ok, clock} end,
      eligible?: &(&1 == target),
      view: fn _, @view, issue -> issue.(target) end,
      get: fn
        %{principal: "in_vm"}, @obs -> {:ok, session}
        _, _ -> {:error, :observation_expired_or_unknown}
      end
    ]

    manager = start_supervised!({Manager, options})

    ctx = %{
      profile: :dev_local,
      principal: :in_vm,
      grants: MapSet.new(["trace.v1"]),
      identity: %{runtime_id: @runtime},
      trace_manager: manager,
      identify: fn ^target -> {:ok, @process} end,
      resolve: fn
        @process -> {:ok, target}
        _ -> {:error, :process_gone}
      end
    }

    %{ctx: ctx, target: target, index: index, manager: manager}
  end

  defp loop do
    receive do
      {:call, from} ->
        GoodBase.TimeZone.normalize_browser("UTC")
        send(from, :done)
        loop()
    end
  end

  defp call(target) do
    send(target, {:call, self()})
    assert_receive :done
  end

  defp command(ctx, op, p),
    do:
      Manager.handle(
        Map.put(ctx, :deadline_ms, System.monotonic_time(:millisecond) + 1000),
        "trace." <> op,
        p
      )

  defp success(ctx, op, p) do
    assert {:ok, data, _} = command(ctx, op, p)
    assert Manager.valid?("trace." <> op, data)
    data
  end

  defp id(run), do: Map.take(run, ["trace_id"])

  test "preflight is read-only and rejects stale, private, generated and overbroad selectors", %{
    ctx: ctx
  } do
    assert {:error, :forbidden} = command(%{ctx | grants: MapSet.new()}, "plan", @plan)
    assert {:error, :forbidden} = command(%{ctx | profile: :production}, "plan", @plan)

    assert {:error, :not_found} =
             command(%{ctx | principal: :same_uid, resolve: fn _ -> flunk() end}, "plan", @plan)

    assert {:error, :target_gone} =
             command(%{ctx | resolve: fn _ -> {:ok, self()} end}, "plan", @plan)

    for name <- [
          "GoodBase.TimeZone.__info__/1",
          "GoodBase.TimeZone.module_info/0",
          "File.read/1",
          "GoodBase.TimeZone.unknown/0"
        ] do
      assert {:error, :invalid_selector} = command(ctx, "plan", %{@plan | "mfas" => [name]})
    end

    assert {:error, :scope_too_broad} =
             command(ctx, "plan", Map.put(@plan, "modules", ["GoodBase.Accounts"]))

    data = success(ctx, "plan", Map.put(@plan, "modules", ["GoodBase.AccountContext"]))
    assert @mfa in data["mfas"]
    assert data["mfas"] == Enum.sort(Enum.uniq(data["mfas"]))
    assert data["excluded"]["compiler"] >= 2
    refute_received {:reserved, _}
  end

  test "a monitored view resolves to the matching handle", %{ctx: ctx} do
    request = Map.put(Map.delete(@plan, "process_id"), "view_id", @view)
    assert %{"process_id" => @process} = success(ctx, "plan", request)
  end

  @tag selector: %{view_id: @view}
  test "a process alone cannot widen a view observation", %{ctx: ctx} do
    assert {:error, :scope_mismatch} = command(ctx, "start", @start)
    refute_received {:reserved, _}
  end

  @tag expires: 50_000
  test "remaining lifetime is checked before reservation", %{ctx: ctx} do
    assert {:error, :observation_closed} = command(ctx, "start", @start)
  end

  test "concurrent receipts share one reservation and a private committed page", %{
    ctx: ctx,
    target: target
  } do
    tasks = for _ <- 1..3, do: Task.async(fn -> success(ctx, "start", @start) end)
    [run | rest] = Task.await_many(tasks)
    assert run["state"] == "active"
    assert Enum.all?(rest, &(id(&1) == id(run)))
    assert_receive {:reserved, _}
    assert_receive {:activated, _, _}
    refute_received {:reserved, _}
    assert {:error, :request_conflict} = command(ctx, "start", Map.put(@start, "max_events", 1))
    assert {:error, :busy} = command(ctx, "start", %{@start | "request_id" => "two"})
    assert {:error, :not_found} = command(%{ctx | principal: :same_uid}, "stop", id(run))
    call(target)
    call(target)
    stopped = success(ctx, "stop", id(run))
    assert stopped["coverage"] == "complete_in_scope"
    assert stopped["counts"]["by_definition"] == %{"d1" => 2}
    assert stopped == success(ctx, "stop", id(run))
    assert stopped == success(ctx, "start", @start)
    page = success(ctx, "read", Map.put(id(run), "limit", 1))
    assert [%{"trace_seq" => 1, "mono_us" => time}] = page["events"]
    assert time >= run["armed_mono_us"]
    assert page["next_cursor"] == "1"

    tail =
      success(ctx, "read", Map.merge(id(run), %{"limit" => 1, "cursor" => page["next_cursor"]}))

    assert [%{"trace_seq" => 2}] = tail["events"]
    assert is_nil(tail["next_cursor"])
    refute Manager.valid?("trace.read", put_in(page, ["counts", "secret"], "SECRET_CANARY"))

    refute Manager.valid?(
             "trace.read",
             put_in(page, ["events", Access.at(0), "args"], ["SECRET_CANARY"])
           )
  end

  test "event limit retains its triggering entry", %{ctx: ctx, target: target} do
    run = success(ctx, "start", Map.put(@start, "max_events", 1))
    call(target)
    assert_receive {:finished, _}
    result = success(ctx, "read", id(run))
    assert result["reason"] == "event_limit"
    assert result["coverage"] == "partial"
    assert result["counts"]["committed"] == 1
    assert result["counts"]["unknown_loss"]
  end

  test "finish recomputes a concurrent close and retries busy without losing cleanup", %{ctx: ctx} do
    Agent.update(TestLease, &%{&1 | pressure: :closing})
    run = success(ctx, "start", @start)
    stopped = success(ctx, "stop", id(run))
    assert_receive {:finished, terminal}
    assert stopped["cleanup"] == "confirmed"
    assert stopped["cutoff_mono_us"] == terminal.cutoff_us
    assert Jason.decode!(terminal.summary)["cutoff_mono_us"] == terminal.cutoff_us
  end

  test "writer pressure cannot claim completeness", %{ctx: ctx, target: target} do
    Agent.update(TestLease, &%{&1 | pressure: true})
    run = success(ctx, "start", @start)
    call(target)
    assert_receive {:finished, _}

    assert %{
             "reason" => "sink_backpressure",
             "counts" => %{"committed" => 0, "unknown_loss" => true}
           } =
             success(ctx, "status", id(run))
  end

  test "setup failures consume quota and stay inspectable", %{ctx: ctx} do
    for {mode, i} <- Enum.with_index([:failed, :stale, :failed, :failed, :failed, :failed]) do
      Agent.update(TestLease, &%{&1 | mode: mode})
      result = success(ctx, "start", %{@start | "request_id" => "req_#{i}"})
      assert result["state"] == "failed"
      assert result["reason"] == if(mode == :stale, do: "code_changed", else: "tracer_conflict")
    end

    assert {:error, :rate_limited} = command(ctx, "start", @start)
  end

  test "trace deadline is independent of dispatch", %{ctx: ctx} do
    run = success(ctx, "start", Map.put(@start, "duration_ms", 100))
    assert_receive {:finished, _}
    assert %{"reason" => "deadline", "cleanup" => "confirmed"} = success(ctx, "status", id(run))
  end

  test "guard loss forces escrow destruction and allows another admission", %{
    ctx: ctx,
    manager: manager
  } do
    run = success(ctx, "start", @start)
    {guard, _} = :sys.get_state(manager).run.guard
    Process.exit(guard, :kill)
    assert_receive {:finished, _}
    assert %{"reason" => "owner_down", "cleanup" => "confirmed"} = success(ctx, "status", id(run))
    next = success(ctx, "start", %{@start | "request_id" => "two"})
    success(ctx, "stop", id(next))
  end

  test "ambiguous teardown fences future starts", %{ctx: ctx} do
    Agent.update(TestLease, &%{&1 | mode: :uncertain})
    assert %{"reason" => "cleanup_unconfirmed"} = success(ctx, "start", @start)

    assert {:error, :cleanup_unconfirmed} =
             command(ctx, "start", %{@start | "request_id" => "two"})
  end

  test "lost acknowledgment reconciles committed sequences without claiming a complete tail", %{
    ctx: ctx,
    target: target
  } do
    Agent.update(TestLease, &%{&1 | pressure: :lost_ack})
    run = success(ctx, "start", @start)
    call(target)
    assert_receive {:finished, _}

    assert %{"coverage" => "partial", "counts" => %{"committed" => 1, "unknown_loss" => true}} =
             success(ctx, "status", id(run))
  end

  test "close notifications are lease-specific and bound the cutoff", %{
    ctx: ctx,
    manager: manager
  } do
    run = success(ctx, "start", @start)
    assert_receive {:reserved, lease}
    at = run["armed_mono_us"] + 1
    send(manager, {:observation_closing, make_ref(), at, at})
    assert %{"state" => "active"} = success(ctx, "status", id(run))
    send(manager, {:observation_closing, lease.token, at, at})
    assert_receive {:finished, _}

    assert %{"reason" => "observation_closed", "cutoff_mono_us" => ^at} =
             success(ctx, "status", id(run))
  end

  test "failure to activate an observation never arms", %{ctx: ctx} do
    Agent.update(TestLease, &%{&1 | activation: {:error, :fenced}})

    assert %{"state" => "failed", "armed_at" => nil, "cleanup" => "confirmed"} =
             success(ctx, "start", @start)
  end

  test "a target exit never exposes the reason or follows a replacement", %{
    ctx: ctx,
    target: target
  } do
    run = success(ctx, "start", @start)
    Process.exit(target, :kill)
    assert_receive {:finished, _}
    assert %{"reason" => "target_exit", "coverage" => "partial"} = success(ctx, "status", id(run))
    assert {:error, :target_gone} = command(ctx, "plan", @plan)
  end

  test "byte reservations cap capture even when the event request is larger", %{
    ctx: ctx,
    target: target
  } do
    run = success(ctx, "start", Map.put(@start, "max_events", 500))
    assert run["effective_max_events"] == 256

    for _ <- 1..16 do
      for _ <- 1..16, do: call(target)
      assert_receive {:append, _, _}
      Process.sleep(21)
    end

    assert_receive {:finished, _}

    assert %{"reason" => "byte_limit", "counts" => %{"accepted" => 256, "committed" => 256}} =
             success(ctx, "status", id(run))
  end

  test "selector misses do not intern untrusted names", %{index: index} do
    misses = for i <- 1..10_000, do: %{"modules" => ["Missing#{i}"], "mfas" => []}
    reject(hd(misses), index)
    before = :erlang.system_info(:atom_count)
    Enum.each(misses, &reject(&1, index))
    assert before == :erlang.system_info(:atom_count)
  end

  defp reject(p, index) do
    assert {:error, :invalid_selector} =
             Selector.resolve(index, p)
  end

  test "unsupported OTP and stale observations leave the sink untouched", %{ctx: ctx} do
    stale = String.replace(@obs, "a", "f")
    assert {:error, :stale_epoch} = command(ctx, "start", %{@start | "observation_id" => stale})
    Agent.update(TestLease, &%{&1 | mode: :unsupported})
    assert {:error, :unsupported_otp} = command(ctx, "start", @start)
    refute_received {:reserved, _}
  end

  test "writer death and owner restart cannot silently continue a trace", %{
    ctx: ctx,
    manager: manager
  } do
    run = success(ctx, "start", @start)
    Process.exit(:sys.get_state(manager).run.writer.pid, :kill)
    assert_receive {:finished, _}
    assert %{"reason" => "writer_down"} = success(ctx, "status", id(run))
    success(ctx, "start", %{@start | "request_id" => "second"})
    {guard, _} = :sys.get_state(manager).run.guard
    ref = Process.monitor(guard)
    Process.exit(manager, :kill)
    assert_receive {:DOWN, ^ref, :process, ^guard, _}
    replacement = replacement(100)
    assert replacement != manager

    assert {:error, :cleanup_unconfirmed} =
             command(%{ctx | trace_manager: replacement}, "start", @start)
  end

  defp replacement(0), do: flunk("supervised manager did not restart")

  defp replacement(retries) do
    case Process.whereis(Manager) do
      nil ->
        Process.sleep(5)
        replacement(retries - 1)

      pid ->
        pid
    end
  end
end
