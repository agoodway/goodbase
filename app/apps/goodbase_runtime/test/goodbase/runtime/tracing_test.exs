defmodule GoodBase.Runtime.TracingTest do
  use GoodBaseWeb.ConnCase, async: false

  alias GoodBase.Runtime
  alias GoodBase.Runtime.{Identity, ProcessRefs, SettingsSave, Tracing}
  alias GoodBase.Runtime.Observation.{Attachments, Cuts}
  alias GoodBase.Runtime.Tracing.{Backend, Manager}

  setup do
    previous = Application.fetch_env(:goodbase_runtime, Tracing)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:goodbase_runtime, Tracing, old)
        :error -> Application.delete_env(:goodbase_runtime, Tracing)
      end
    end)

    :ok
  end

  test "only explicit, supported local activation with selected project apps binds trace" do
    Application.delete_env(:goodbase_runtime, Tracing)
    assert %{features: [], children: [], observation: []} = Tracing.composition()

    for opts <- [
          [enabled: true],
          [enabled: true, applications: [:kernel, :goodbase_runtime]],
          [enabled: false, applications: [:goodbase]],
          [enabled: true, applications: ["goodbase"]]
        ] do
      Application.put_env(:goodbase_runtime, Tracing, opts)
      assert Tracing.composition().features == []
    end
  end

  @tag skip: :os.type() != {:unix, :linux} && "Local Runtime requires Linux"
  test "disposable VM isolates reload, foreign tracing and generation loss" do
    if Backend.supported?() do
      paths =
        Enum.flat_map(
          [Manager, GoodBase.TimeZone, Jason, :telemetry],
          &["-pa", Path.dirname(:code.which(&1))]
        )

      script = Path.join(__DIR__, "tracing/server_probe_helper.exs")
      args = ["--erl", "+S 4:4"] ++ paths ++ [script]

      {output, status} =
        System.cmd(System.find_executable("elixir"), args,
          cd: Path.expand("../../../../..", __DIR__),
          stderr_to_stdout: true
        )

      assert status == 0, output
      assert output =~ ~r/0 failures|[0-9]+ passed/
      refute output =~ "SECRET_CANARY"
    end
  end

  describe "joined recorder" do
    @describetag skip: if(Backend.supported?(), do: false, else: "Requires OTP trace sessions")
    setup :register_and_log_in_user

    setup context do
      Application.put_env(:goodbase_runtime, Tracing,
        enabled: true,
        applications: [:goodbase, :goodbase_web]
      )

      SettingsSave.start_recorder(context)
      selected = SettingsSave.connect(context)
      session = request("observe.start", Map.put(selected.selector, "grace_ms", 0))

      scope = %{
        "observation_id" => session["observation_id"],
        "view_id" => session["selector"]["view_id"],
        "mfas" => ["GoodBase.Accounts.update_account_settings/2"]
      }

      %{scope: scope, selected: selected, observation: Map.take(scope, ["observation_id"])}
    end

    test "one connected save records private entries and contaminates overlapping cuts", t do
      assert "trace.start" in request("overview", %{})["operations"]
      other = SettingsSave.connect(t)
      window = window()
      before = request("observe.events", window)
      assert before["coverage"]["trace"] == "clear"
      assert {:ok, %{"data" => peer}} = foreign("observe.start", %{"window" => true})
      assert %{"process_id" => "pr_" <> _ = process} = plan = request("trace.plan", t.scope)

      assert [%{"source" => %{"path" => "app/apps/goodbase/lib/goodbase/accounts.ex"}}] =
               plan["definitions"]

      assert {:ok, ^process} = ProcessRefs.identify(t.selected.view.pid)
      trace = start_trace(t.scope)
      assert {:error, %{"error" => %{"code" => "not_found"}}} = foreign("trace.stop", trace)
      SettingsSave.save(other)
      SettingsSave.save(t.selected)

      assert %{"cleanup" => "confirmed", "reason" => "requested", "counts" => %{"committed" => 1}} =
               request("trace.stop", trace)

      assert %{
               "events" => [%{"kind" => "beam.call", "definition_id" => "d1", "phase" => "point"}]
             } = page = request("trace.read", trace)

      for private <- [
            t.selected.selector["tab"],
            t.selected.account.id,
            "America/Chicago",
            "#PID",
            "header",
            "token"
          ] do
        refute Jason.encode!(page) =~ private
      end

      for op <- ~w(trace.status trace.stop trace.read) do
        assert {:error, %{"error" => %{"code" => "not_found"}}} = foreign(op, trace)
      end

      replay = request("observe.events", Map.put(window, "snapshot", before["snapshot"]))
      assert replay["coverage"]["trace"] == "clear"

      assert {:ok, %{"data" => peer_page}} =
               foreign("observe.events", Map.take(peer, ["observation_id"]))

      assert peer_page["coverage"]["trace"] == "active"
      refute Jason.encode!(peer_page) =~ trace["trace_id"]
      refute Jason.encode!(peer_page) =~ "beam.call"

      for ref <- [window, t.observation] do
        request("observe.stop", ref)
        sealed = await("observe.get", ref, "state", ["sealed"])
        assert sealed["coverage"]["trace"] == "active"
        events = request("observe.events", ref)
        assert events["revision"] == sealed["revision"]
        refute Jason.encode!(events) =~ trace["trace_id"]
        refute Jason.encode!(events) =~ "beam.call"
      end

      recent = request("observe.recent", %{"since_ms" => 10_000})
      assert recent["coverage"]["trace"] == "active"
      refute Jason.encode!(recent) =~ trace["trace_id"]
      assert request("observe.get", window())["coverage"]["trace"] == "clear"
    end

    test "deadline with no calls still contaminates a TTL cut", t do
      ttl = window(1000)
      trace = start_trace(Map.put(t.scope, "duration_ms", 150))

      assert %{"reason" => "deadline", "cleanup" => "confirmed"} =
               await("trace.status", trace, "state", ["stopped", "failed"])

      assert request("trace.read", trace)["events"] == []
      assert await("observe.get", ttl, "state", ["sealed"])["coverage"]["trace"] == "active"
    end

    test "zero grace fences the active lease and cleans up without entries", t do
      trace = start_trace(t.scope)
      request("observe.stop", t.observation)
      sealed = await("observe.get", t.observation, "state", ["sealed"])
      assert sealed["coverage"]["trace"] in ["active", "unknown"]
      assert request("trace.read", trace)["coverage"] == "unavailable"
      assert request("observe.get", t.observation)["revision"] == sealed["revision"]

      assert {:error, %{"error" => %{"code" => "observation_closed"}}} =
               Runtime.request("trace.plan", t.scope)
    end

    test "window targets must resolve to eligible workers", t do
      scope = Map.merge(Map.delete(t.scope, "view_id"), window())

      for name <- [Manager, Attachments, Cuts, Identity, :init] do
        {:ok, id} = ProcessRefs.identify(Process.whereis(name))

        assert {:error, %{"error" => %{"code" => "target_gone"}}} =
                 Runtime.request("trace.plan", Map.put(scope, "process_id", id))
      end

      {:ok, id} = ProcessRefs.identify(t.selected.view.pid)
      process = Map.put(scope, "process_id", id)
      assert %{"process_id" => ^id} = request("trace.plan", process)

      assert {:error, %{"error" => %{"code" => "invalid_selector"}}} =
               Runtime.request("trace.plan", %{process | "mfas" => ["String.length/1"]})
    end
  end

  defp window(ttl \\ 10_000) do
    request("observe.start", %{"window" => true, "grace_ms" => 0, "ttl_ms" => ttl})
    |> Map.take(["observation_id"])
  end

  defp start_trace(scope) do
    assert %{"state" => "active", "trace_id" => id} =
             request("trace.start", Map.put(scope, "request_id", "save"))

    %{"trace_id" => id}
  end

  defp request(op, params) do
    assert {:ok, %{"data" => data}} = Runtime.request(op, params)
    data
  end

  defp foreign(op, params) do
    {:ok, identity} = Identity.current()

    Runtime.dispatch_local(%{
      "version" => 1,
      "worktree_id" => identity.worktree_id,
      "runtime_id" => identity.runtime_id,
      "operation" => op,
      "params" => params,
      "budget_ms" => 1000
    })
  end

  defp await(op, params, key, values, attempts \\ 200) do
    data = request(op, params)

    cond do
      data[key] in values ->
        data

      attempts == 0 ->
        flunk("Timed out waiting for #{op}")

      true ->
        Process.sleep(10)
        await(op, params, key, values, attempts - 1)
    end
  end
end
