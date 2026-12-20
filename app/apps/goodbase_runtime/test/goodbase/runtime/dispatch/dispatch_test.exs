defmodule GoodBase.Runtime.DispatchTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias GoodBase.Runtime
  alias GoodBase.Runtime.Contract.Request
  alias GoodBase.Runtime.Dispatch
  alias GoodBase.Runtime.Identity

  defmodule DiagnosticFixture do
    @moduledoc false
    def operations, do: ["diagnose"]

    def normalize("diagnose", %{"limit" => n} = params) when map_size(params) == 1 and n in 1..10,
      do: {:ok, params}

    def normalize(_, _), do: {:error, :invalid_request}
    def valid?("diagnose", data), do: data == %{"total" => 1}
    def handle(_, "diagnose", %{"limit" => 1}), do: {:ok, %{"total" => 1}, []}
    def handle(_, _, _), do: {:ok, %{"private" => "secret"}, []}
  end

  @app Path.expand("../../../../../..", __DIR__)
  @fixtures Path.expand("../../../fixtures/wire", __DIR__)

  defp fixture(path),
    do: @fixtures |> Path.join(path <> ".json") |> File.read!() |> Jason.decode!()

  defp wire(op) do
    {:ok, identity} = Identity.current()

    %{
      fixture("requests/" <> op)
      | "worktree_id" => identity.worktree_id,
        "runtime_id" => identity.runtime_id
    }
  end

  defp options do
    parent = self()

    handler = fn name ->
      fn ctx, op, params ->
        send(parent, {name, ctx, op, params})
        {:ok, fixture("responses/" <> op)["data"], []}
      end
    end

    [
      inspection: handler.(:inspection),
      catalog: handler.(:catalog),
      identify: fn pid -> {:ok, pid} end,
      resolve: fn ctx, id ->
        send(parent, {:resolve, ctx.identity, ctx.grants, id})
        {:ok, parent}
      end,
      component_count: fn -> 6 end
    ]
  end

  defp start_dispatch(overrides \\ []) do
    start_supervised!({Identity, app_dir: @app})
    start_supervised!({Dispatch, Keyword.merge(options(), overrides)})
  end

  defp error(result, code) do
    assert {:error, %{"ok" => false, "data" => nil, "error" => %{"code" => ^code}} = envelope} =
             result

    envelope
  end

  test "no on-demand boot or authorization from identity alone" do
    assert {:error, :disabled} = Identity.current()
    error(Runtime.request("health", %{}), "disabled")
    error(Runtime.dispatch_local(fixture("requests/hello")), "disabled")
    start_supervised!({Identity, app_dir: @app})
    error(Runtime.dispatch_local(wire("hello")), "disabled")
    refute Process.whereis(Dispatch)
  end

  test "only a complete reviewed registry can start" do
    start_supervised!({Identity, app_dir: @app})

    for opts <- [
          [],
          Keyword.put(options(), :features, [{"observation.v1", DiagnosticFixture}]),
          Keyword.put(options(), :features, [
            {"diagnostics.v1", DiagnosticFixture},
            {"diagnostics.v1", DiagnosticFixture}
          ]),
          Keyword.delete(options(), :resolve),
          options() ++ options(),
          Keyword.put(options(), :profile, :production),
          Keyword.put(options(), :grants, MapSet.new(["trace.v1"]))
        ] do
      assert {:error, _} = start_supervised({Dispatch, opts})
    end

    error(Runtime.request("overview", %{}), "disabled")
  end

  test "only granted groups are advertised or dispatched" do
    start_dispatch(
      features: [{"diagnostics.v1", DiagnosticFixture}],
      grants: MapSet.new(["inspection.v1"])
    )

    assert {:ok, %{"data" => data}} = Runtime.request("overview", %{})
    refute "diagnose" in data["operations"]
    error(Runtime.request("diagnose", %{"limit" => 1}), "access_denied")
  end

  test "feature validation and release checks cover both adapters" do
    start_dispatch(features: [{"diagnostics.v1", DiagnosticFixture}])
    request = %{wire("overview") | "operation" => "diagnose", "params" => %{"limit" => 1}}
    assert {:ok, %{"data" => %{"total" => 1}}} = Runtime.dispatch_local(request)
    error(Runtime.request("diagnose", %{}), "invalid_request")
    error(Runtime.request("diagnose", %{"limit" => 2}), "invalid_projection")
    Dispatch.revoke()
    error(Runtime.dispatch_local(request), "access_denied")
  end

  test "both adapters use the same fixed handlers, schema defaults and projection" do
    start_dispatch()
    {:ok, identity} = Identity.current()

    for op <- Request.operations() do
      request = wire(op)
      assert {:ok, normalized} = Request.validate(request, identity)
      handler = if op in ~w(component components), do: :catalog, else: :inspection
      expected = fixture("responses/" <> op)["data"]
      assert {:ok, %{"data" => ^expected}} = Runtime.dispatch_local(request)
      assert_receive {^handler, %{principal: :same_uid}, ^op, params}
      assert params == normalized["params"]

      assert {:ok, %{"data" => ^expected}} =
               Runtime.request(op, request["params"], runtime_id: identity.runtime_id)

      assert_receive {^handler, %{principal: :in_vm}, ^op, ^params}
    end
  end

  test "trusted context carries generation, budget, grants and bound reference functions" do
    start_dispatch()
    {:ok, identity} = Identity.current()
    before = System.monotonic_time(:millisecond)
    assert {:ok, result} = Runtime.request("overview", %{}, budget_ms: 500)
    assert_receive {:inspection, ctx, "overview", %{}}
    assert ctx.identity == identity
    assert ctx.profile == :dev_local
    assert ctx.grants == MapSet.new(["inspection.v1"])
    assert ctx.deadline_ms >= before + 495
    assert ctx.deadline_ms <= System.monotonic_time(:millisecond) + 500
    assert ctx.component_count == 6
    assert ctx.capabilities == result["data"]["capabilities"]
    assert ctx.operations == Request.operations()
    assert ctx.identify.(self()) == {:ok, self()}
    assert ctx.resolve.("id") == {:ok, self()}
    assert_receive {:resolve, ^identity, grants, "id"}
    assert grants == ctx.grants

    assert result["coverage"]["gaps"] == [
             %{"section" => "build_id", "code" => "unavailable", "count" => nil}
           ]
  end

  test "hello is transport only and validates both handles without invoking collectors" do
    start_dispatch(component_count: fn -> raise "unexpected" end)
    {:ok, identity} = Identity.current()
    hello = wire("hello")
    assert {:ok, reply} = Runtime.dispatch_local(hello)
    assert reply["data"] == %{"started_at" => identity.started_at, "protocol_versions" => [1]}
    assert reply["runtime_id"] == identity.runtime_id
    error(Runtime.request("hello", %{}), "invalid_request")
    error(Runtime.dispatch_local(%{hello | "version" => 2}), "unsupported_version")

    stale =
      error(
        Runtime.dispatch_local(%{
          hello
          | "runtime_id" => fixture("requests/hello")["runtime_id"]
        }),
        "stale_instance"
      )

    assert stale["runtime_id"] == nil
    mismatch = error(Runtime.dispatch_local(fixture("requests/hello")), "identity_mismatch")
    assert mismatch["worktree_id"] == nil
    assert mismatch["runtime_id"] == nil
    error(Runtime.dispatch_local(Map.put(hello, "grants", [])), "invalid_request")
    error(Runtime.request("health", %{}, profile: :production), "invalid_request")
    error(Runtime.request("health", %{"principal" => "same_uid"}), "invalid_request")
    error(Runtime.request("trace.start", %{}), "invalid_request")
    refute_received {:inspection, _, _, _}
  end

  test "handler errors, malformed results and exceptions never disclose private fields" do
    handler = fn _, op, _ ->
      case op do
        "health" -> {:ok, Map.put(fixture("responses/health")["data"], "private", "CANARY"), []}
        "overview" -> raise "CANARY"
        "processes" -> exit("CANARY")
        "supervision" -> throw("CANARY")
        "process" -> {:error, :process_gone}
      end
    end

    start_dispatch(inspection: handler)

    log =
      capture_log(fn ->
        for {op, code} <- [
              {"health", "invalid_projection"},
              {"overview", "internal"},
              {"processes", "internal"},
              {"supervision", "internal"},
              {"process", "process_gone"}
            ] do
          envelope = error(Runtime.dispatch_local(wire(op)), code)
          refute Jason.encode!(envelope) =~ "CANARY"
        end
      end)

    refute log =~ "CANARY"
  end

  defp blocked_dispatch do
    parent = self()

    start_dispatch(
      inspection: fn _, "health", _ ->
        send(parent, {:started, self()})

        receive do
          :finish -> {:ok, fixture("responses/health")["data"], []}
        end
      end
    )

    start_supervised!(Task.Supervisor)
  end

  defp blocked_call(supervisor, budget \\ 1000) do
    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Runtime.request("health", %{}, budget_ms: budget)
      end)

    assert_receive {:started, worker}, 500
    {task, worker}
  end

  test "four shared slots reject overflow immediately and recover on caller death" do
    supervisor = blocked_dispatch()
    [{task, worker} | rest] = for _ <- 1..4, do: blocked_call(supervisor)
    error(Runtime.dispatch_local(wire("health")), "busy")
    ref = Process.monitor(worker)
    Task.shutdown(task, :brutal_kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 500
    assert {:ok, _} = Runtime.dispatch_local(wire("hello"))

    for {pending, pid} <- rest do
      send(pid, :finish)
      assert {:ok, _} = Task.await(pending)
    end
  end

  test "timeout terminates work even when the handler ignores its deadline" do
    {task, worker} = blocked_call(blocked_dispatch(), 150)
    ref = Process.monitor(worker)
    error(Task.await(task, 1000), "timeout")
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 500
    assert {:ok, _} = Runtime.dispatch_local(wire("hello"))
  end

  test "revocation cancels active reads and denies all later reads" do
    {task, worker} = blocked_call(blocked_dispatch())
    ref = Process.monitor(worker)
    assert :ok = Dispatch.revoke()
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 500
    denied = error(Task.await(task), "access_denied")
    refute denied["error"]["retryable"]
    error(Runtime.dispatch_local(wire("hello")), "access_denied")
    error(Runtime.request("health", %{}), "access_denied")
    refute_received {:started, _}
  end

  test "dispatcher shutdown cancels the worker and fails the pinned call" do
    {task, worker} = blocked_call(blocked_dispatch())
    ref = Process.monitor(worker)
    stop_supervised!(Dispatch)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 500
    error(Task.await(task), "stale_instance")
    error(Runtime.request("overview", %{}), "disabled")
  end

  test "named generations isolate their grants and handlers" do
    start_dispatch(grants: MapSet.new())
    start_supervised!({Identity, name: TestIdentity, app_dir: @app}, id: TestIdentity)
    opts = Keyword.merge(options(), name: TestDispatch, identity: TestIdentity)
    start_supervised!({Dispatch, opts}, id: TestDispatch)
    {:ok, identity} = Identity.current(TestIdentity)
    assert {:ok, reply} = Dispatch.request(TestDispatch, "health", %{})
    assert reply["runtime_id"] == identity.runtime_id
    error(Dispatch.dispatch_local(TestDispatch, wire("hello")), "stale_instance")
    error(Runtime.request("health", %{}), "access_denied")
  end

  test "replacement before release discards valid results" do
    {task, worker} = blocked_call(blocked_dispatch())
    stop_supervised!(Identity)
    start_supervised!({Identity, app_dir: @app})
    send(worker, :finish)
    error(Task.await(task), "stale_instance")
    error(Runtime.request("health", %{}), "stale_instance")
    refute_received {:started, _}
  end
end
