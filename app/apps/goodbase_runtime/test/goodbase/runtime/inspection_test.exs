defmodule GoodBase.Runtime.InspectionTest do
  use ExUnit.Case, async: false

  alias GoodBase.Runtime.Contract.Envelope
  alias GoodBase.Runtime.Contract.Frame
  alias GoodBase.Runtime.Contract.Request
  alias GoodBase.Runtime.Inspection
  alias GoodBase.Runtime.ProcessRefs

  @identity %{
    runtime_id: "ri_00000000000000000000000000000001",
    worktree_id: "wt_" <> String.duplicate("0", 64),
    started_at: "2026-12-13T15:00:00.000Z",
    environment: "dev",
    build_id: nil
  }
  @capability %{
    "id" => "inspection.v1",
    "enabled" => true,
    "reason" => nil,
    "max_ms" => 1000,
    "max_bytes" => 65_536
  }
  @secret "never-project-this"

  setup do
    identity = Map.put(@identity, :started_mono_ms, now() - 100)
    refs = start_supervised!({ProcessRefs, name: nil, identity: fn -> {:ok, identity} end})
    grant = %{identity: identity, profile: :dev_local, grants: MapSet.new(["inspection.v1"])}

    ctx =
      Map.merge(grant, %{
        identify: &ProcessRefs.identify(&1, refs),
        resolve: &ProcessRefs.resolve(grant, &1, refs),
        operations: Request.operations(),
        capabilities: [@capability],
        component_count: fn -> 6 end,
        whereis: fn _ -> nil end
      })

    %{ctx: ctx}
  end

  test "overview distinguishes selection from startup and caps the sorted list", %{ctx: ctx} do
    ctx = Map.merge(ctx, %{selected_apps: [:web, :core], started_apps: [:core]})
    {data, gaps} = inspect_read(ctx, "overview")

    assert data["apps"] == [
             %{"id" => "core", "started" => true},
             %{"id" => "web", "started" => false}
           ]

    assert data["uptime_ms"] >= 100
    assert data["component_count"] == 6
    assert data["operations"] == Request.operations()
    assert data["capabilities"] == [@capability]
    assert gaps == [{"build_id", "unavailable", nil}]
    apps = Enum.map(1..65, &String.to_atom("fixture_app_#{&1}"))

    assert {%{"returned" => 64, "total" => 65}, [_, {"apps", "row_limit", 1}]} =
             inspect_read(%{ctx | selected_apps: apps}, "overview")
  end

  test "health requires ETS, ignores DebugLog and distinguishes uncertain checks from failure", %{
    ctx: ctx
  } do
    target = self()

    healthy = fn
      GoodBase.DebugLog.Supervisor -> raise "unexpected"
      _ -> target
    end

    ctx = Map.merge(ctx, %{whereis: healthy, cache_available?: true})
    assert {%{"status" => "ok", "returned" => 5}, []} = inspect_read(ctx, "health")

    assert {%{"status" => "degraded"}, []} =
             inspect_read(%{ctx | cache_available?: false}, "health")

    uncertain = fn
      GoodBase.Repo -> :unavailable
      _ -> target
    end

    ctx = %{ctx | whereis: uncertain}

    assert {%{"status" => "unknown"}, [{"checks", "unavailable", 1}]} =
             inspect_read(ctx, "health")

    assert {%{"status" => "degraded"}, [_]} =
             inspect_read(%{ctx | cache_available?: false}, "health")

    assert {%{"status" => "degraded"}, []} =
             inspect_read(%{ctx | whereis: fn _ -> nil end}, "health")
  end

  test "same PID across health, supervisor and detail without exposing mailbox or state", %{
    ctx: ctx
  } do
    target = sleeper()
    send(target, @secret)
    before_flags = :erlang.trace_info(target, :flags)
    ctx = registrations(ctx, %{GoodBase.Supervisor => target})
    {health, []} = inspect_read(ctx, "health")
    id = hd(health["checks"])["process_id"]

    assert {%{"nodes" => [%{"process_id" => ^id}]}, []} =
             inspect_read(ctx, "supervision", %{"depth" => 0, "root" => "core"})

    {data, []} = inspect_read(ctx, "process", %{"id" => id})

    assert %{"process_id" => ^id, "component_id" => "core.supervisor", "message_queue_len" => 1} =
             data["process"]

    assert :erlang.trace_info(target, :flags) == before_flags
    assert Process.info(target, :message_queue_len) == {:message_queue_len, 1}
    ref = Process.monitor(target)
    Process.exit(target, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert {:error, :process_gone} = Inspection.handle(timed(ctx), "process", %{"id" => id})
  end

  test "bounds enumeration before and after listing and permits an empty snapshot", %{ctx: ctx} do
    ctx =
      Map.merge(ctx, %{
        process_count: 10_001,
        list_processes: fn -> raise "must not enumerate" end
      })

    params = %{"sort" => "queue", "limit" => 1}
    assert {:error, :scan_limit} = Inspection.handle(timed(ctx), "processes", params)
    ctx = %{ctx | process_count: 10_000, list_processes: fn -> List.duplicate(self(), 10_001) end}
    assert {:error, :scan_limit} = Inspection.handle(timed(ctx), "processes", params)

    assert {%{"total" => 0, "examined" => 0, "processes" => []}, []} =
             inspect_read(%{ctx | list_processes: fn -> [] end}, "processes")
  end

  test "top K uses PID tie order, one allowlist, precise loss counts and only returned handles",
       %{ctx: ctx} do
    [a, b, c] = Enum.sort([sleeper(), sleeper(), sleeper()])
    parent = self()

    info = fn pid, [:status, :message_queue_len, :memory, :reductions] ->
      case pid do
        ^a -> stats(1, 2, 3)
        ^b -> stats(1, 4, 1)
        ^c -> stats(0, 1, 9)
        ^parent -> nil
      end
    end

    ctx =
      Map.merge(ctx, %{
        list_processes: fn -> [c, b, a | List.duplicate(parent, 829)] end,
        process_info: info,
        identify: fn pid ->
          send(parent, {:identified, pid})
          ctx.identify.(pid)
        end
      })

    for {metric, expected} <- [{"queue", a}, {"memory", b}, {"reductions", c}] do
      {data, gaps} = inspect_read(ctx, "processes", %{"sort" => metric, "limit" => 1})

      assert %{"population_at_start" => 832, "examined" => 512, "returned" => 1, "total" => nil} =
               data

      assert hd(data["processes"])["status"] == "unknown"

      assert gaps == [
               {"processes", "sample_limit", 320},
               {"processes", "process_gone", 509},
               {"processes", "row_limit", 2}
             ]

      assert_received {:identified, ^expected}
      refute_received {:identified, _}
    end
  end

  test "reference exhaustion leaves sampled fields intact", %{ctx: ctx} do
    target = self()

    ctx =
      Map.merge(ctx, %{
        list_processes: fn -> [target] end,
        identify: fn _ -> {:error, :reference_limit} end
      })

    assert {%{"processes" => [%{"process_id" => nil}], "total" => 1},
            [{"processes", "reference_limit", 1}]} =
             inspect_read(ctx, "processes")
  end

  test "depth two walks only registered subtrees in breadth-first order", %{ctx: ctx} do
    core = sleeper()
    web = sleeper()
    debug = sleeper()
    telemetry = sleeper()
    dynamic = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    ctx =
      registrations(ctx, %{
        GoodBase.Supervisor => core,
        GoodBaseWeb.Supervisor => web,
        GoodBase.DebugLog.Supervisor => debug,
        GoodBaseWeb.Telemetry => telemetry
      })

    owner = self()

    children = fn pid ->
      send(owner, {:read, pid})

      case pid do
        ^core -> [child(dynamic, :supervisor), child(debug, :supervisor), child(:undefined)]
        ^web -> [child(telemetry, :supervisor), child(:restarting)]
        ^debug -> [child(owner)]
        ^telemetry -> [child(owner)]
      end
    end

    ctx = Map.put(ctx, :which_children, children)

    {data, [{"nodes", "unsupported_subtree", 1}]} =
      inspect_read(ctx, "supervision", %{"depth" => 2})

    nodes = data["nodes"]
    assert Enum.map(nodes, & &1["index"]) == Enum.to_list(0..8)
    assert Enum.map(nodes, & &1["parent_index"]) == [nil, nil, 0, 0, 0, 1, 1, 3, 5]
    assert Enum.at(nodes, 3)["component_id"] == "core.debug_log"
    assert Enum.at(nodes, 4)["state"] == "undefined"
    assert Enum.at(nodes, 6)["state"] == "restarting"
    assert_received {:read, ^core}
    assert_received {:read, ^web}
    assert_received {:read, ^debug}
    assert_received {:read, ^telemetry}
    refute_received {:read, _}

    assert {%{"returned" => 3, "total" => 7}, [{"nodes", "row_limit", 4}]} =
             inspect_read(ctx, "supervision", %{"limit" => 3})
  end

  test "blocked OTP supervisor call times out independently of a healthy sibling", %{ctx: ctx} do
    blocked = sleeper()
    web = start_supervised!({Task.Supervisor, []})
    {:ok, task} = Task.Supervisor.start_child(web, fn -> Process.sleep(:infinity) end)
    ctx = registrations(ctx, %{GoodBase.Supervisor => blocked, GoodBaseWeb.Supervisor => web})
    start = now()
    {data, [{"nodes", "timeout", nil}]} = inspect_read(ctx, "supervision")
    assert now() - start < 500
    assert [_, _, %{"parent_index" => 1, "process_id" => id}] = data["nodes"]
    assert {:ok, ^task} = ctx.resolve.(id)
  end

  test "limits inspected children per parent and skips remote PIDs", %{ctx: ctx} do
    remote =
      :erlang.binary_to_term(<<131, 88, 119, 14, "remote@fixture", 1::32, 0::32, 0::32>>, [:safe])

    assert node(remote) == :remote@fixture
    ctx = registrations(ctx, %{GoodBase.Supervisor => self()})
    children = fn _ -> [child(remote) | List.duplicate(child(:undefined), 128)] end

    {data, gaps} =
      inspect_read(Map.put(ctx, :which_children, children), "supervision", %{
        "root" => "core",
        "limit" => 100
      })

    assert data["returned"] == 100
    assert data["total"] == nil

    assert gaps == [
             {"nodes", "scan_limit", nil},
             {"nodes", "remote_child", 1},
             {"nodes", "row_limit", 28}
           ]
  end

  test "live VM sampling reads no SQL and leaves Repo subscriptions unchanged", %{ctx: ctx} do
    {:ok, _} = Application.ensure_all_started(:telemetry)
    query = [:goodbase, :repo, :query]
    observer = make_ref()
    :ok = :telemetry.attach(observer, query, &__MODULE__.query/4, self())
    on_exit(fn -> :telemetry.detach(observer) end)
    handlers = :telemetry.list_handlers(query)
    owner = self()

    lookup = fn name ->
      if name == GoodBase.Supervisor, do: send(owner, {:collector, self()})
      Process.whereis(name)
    end

    ctx = %{ctx | whereis: lookup}
    inspect_read(ctx, "health")
    {data, _} = inspect_read(ctx, "processes", %{"limit" => 100})
    assert data["examined"] == min(512, data["population_at_start"])
    assert data["returned"] in 1..100
    assert :telemetry.list_handlers(query) == handlers
    assert_received {:collector, health}
    assert_received {:collector, processes}
    refute_received {:repo_query, ^health}
    refute_received {:repo_query, ^processes}
  end

  def query(_, _, _, owner), do: send(owner, {:repo_query, self()})

  test "vanished children and failed branches preserve usable siblings", %{ctx: ctx} do
    pid = sleeper()
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    core = self()
    ctx = registrations(ctx, %{GoodBase.Supervisor => core, GoodBaseWeb.Supervisor => sleeper()})

    children = fn
      ^core -> [child(pid)]
      _ -> raise @secret
    end

    {data, gaps} = inspect_read(Map.put(ctx, :which_children, children), "supervision")
    assert List.last(data["nodes"])["state"] == "gone"
    assert gaps == [{"nodes", "unavailable", nil}, {"nodes", "process_gone", 1}]
  end

  test "deadline, worker loss and caller death bound outstanding reads", %{ctx: ctx} do
    assert {:error, :timeout} =
             Inspection.handle(Map.put(ctx, :deadline_ms, now()), "health", %{})

    crash = fn _ -> Process.exit(self(), :kill) end

    assert {:error, :unavailable} =
             Inspection.handle(timed(%{ctx | whereis: crash}), "health", %{})

    owner = self()

    block = fn _ ->
      send(owner, {:worker, self()})

      receive do
        {:heap_limit, ref} -> send(owner, {ref, Process.info(self(), :max_heap_size)})
      end

      Process.sleep(:infinity)
    end

    # Far enough away that only the caller's death can end the worker.
    blocked = Map.merge(ctx, %{whereis: block, deadline_ms: now() + 60_000})
    caller = spawn(fn -> Inspection.handle(blocked, "health", %{}) end)

    assert_receive {:worker, worker}
    ref = Process.monitor(worker)

    # The worker must process our monitor before the watcher can kill it.
    send(worker, {:heap_limit, ref})
    assert_receive {^ref, {:max_heap_size, %{size: 1_000_000, kill: true, error_logger: false}}}

    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}
  end

  defp inspect_read(ctx, op, params \\ %{}) do
    {:ok, request} = Request.local(op, params, [], ctx.identity)
    assert {:ok, data, gaps} = Inspection.handle(timed(ctx), op, request["params"])
    meta = Map.merge(ctx.identity, %{captured_at: ctx.identity.started_at, duration_ms: 1})
    assert {:ok, envelope} = Envelope.success(request, meta, data, gaps)
    {:ok, bytes} = Frame.encode(:response, envelope)
    refute IO.iodata_to_binary(bytes) =~ @secret
    {data, Enum.map(envelope["coverage"]["gaps"], &{&1["section"], &1["code"], &1["count"]})}
  end

  defp sleeper, do: start_supervised!({Task, fn -> Process.sleep(:infinity) end}, id: make_ref())
  defp now, do: System.monotonic_time(:millisecond)
  defp timed(ctx), do: Map.put(ctx, :deadline_ms, now() + 1000)
  defp registrations(ctx, names), do: %{ctx | whereis: &Map.get(names, &1)}
  defp child(pid, kind \\ :worker), do: {@secret, pid, kind, [@secret]}

  defp stats(queue, bytes, reductions),
    do: [status: :other, message_queue_len: queue, memory: bytes, reductions: reductions]
end
