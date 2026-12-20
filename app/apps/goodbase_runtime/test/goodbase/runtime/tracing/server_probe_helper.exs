ExUnit.start()
Application.load(:goodbase)
Application.put_env(:goodbase, :active_apps, [:goodbase, :goodbase_runtime])

Application.put_env(:goodbase_runtime, GoodBase.Runtime.Tracing,
  enabled: true,
  applications: [:goodbase]
)

{:ok, _} = Application.ensure_all_started(:telemetry)
Code.ensure_loaded!(GoodBase.TimeZone)

defmodule ServerProbe do
  use ExUnit.Case

  alias GoodBase.Runtime
  alias GoodBase.Runtime.{Development, Generation, Identity, ProcessRefs}
  alias GoodBase.Runtime.Observation.Attachments
  alias GoodBase.Runtime.Tracing.Manager
  alias GoodBase.Storage.MemoryStore

  @mfa {GoodBase.TimeZone, :normalize_browser, 1}
  @foreign {MemoryStore, :keys, 0}

  setup tags do
    [{Generation, slots}] = Development.children()
    start_supervised!({Generation, Keyword.delete(slots, :listener)})
    target = start_supervised!(MemoryStore)
    {:ok, ref} = ProcessRefs.identify(target)

    session =
      request("observe.start", %{"window" => true, "grace_ms" => Map.get(tags, :grace, 500)})

    params = %{
      "observation_id" => session["observation_id"],
      "process_id" => ref,
      "request_id" => "probe",
      "mfas" => ["GoodBase.TimeZone.normalize_browser/1"]
    }

    foreign = :trace.session_create(:foreign, self(), [])
    :trace.function(foreign, @foreign, true, [:local])
    :trace.process(foreign, target, true, [:call, :arity])
    on_exit(fn -> :trace.session_destroy(foreign) end)
    %{target: target, params: params, foreign: foreign}
  end

  test "reload stops the run and invalidates its original source", t do
    trace = start_trace(t)
    invoke(t.target)
    {module, original, path} = :code.get_object_code(GoodBase.TimeZone)

    on_exit(fn ->
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, path, original)
    end)

    Code.compiler_options(ignore_module_conflict: true)

    Code.compile_string(
      "defmodule GoodBase.TimeZone do\n def normalize_browser(_), do: :changed\nend"
    )

    result = eventually(fn -> terminal(trace) end)
    assert result["reason"] == "code_changed"
    assert result["cleanup"] == "confirmed"
    assert [%{"source" => nil}] = result["definitions"]
    clean(t)
  end

  test "observation close drains private entries and leaves foreign patterns intact", t do
    trace = start_trace(t)
    invoke(t.target)
    request("observe.stop", Map.take(t.params, ["observation_id"]))
    result = eventually(fn -> terminal(trace) end)
    assert result["reason"] == "observation_closed"
    assert result["cleanup"] == "confirmed"
    assert [%{"kind" => "beam.call"}] = request("trace.read", trace)["events"]
    clean(t)
  end

  @tag grace: 0
  test "an interrupted seal stays conservative while confirmed teardown permits a fresh run", t do
    trace = start_trace(t)
    request("observe.stop", Map.take(t.params, ["observation_id"]))
    clean(t)
    assert request("trace.read", trace)["coverage"] == "unavailable"

    eventually(fn ->
      session = request("observe.recent", %{"since_ms" => 1})
      session["coverage"]["trace"] == "clear"
    end)

    session = request("observe.start", %{"window" => true})

    second =
      start_trace(%{t | params: %{t.params | "observation_id" => session["observation_id"]}})

    assert request("trace.stop", second)["cleanup"] == "confirmed"
    clean(t)
  end

  test "sink reset interrupts capture and invalidates the observation epoch", t do
    trace = start_trace(t)
    epoch = request("observe.status", %{})["epoch"]
    assert :ok = Attachments.reset(epoch)
    clean(t)

    assert {:error, %{"error" => %{"code" => "recorder_restarted"}}} =
             Runtime.request("trace.read", trace)

    assert request("observe.recent", %{"since_ms" => 100})["coverage"]["trace"] == "unknown"
  end

  test "manager loss destroys hooks and the replacement generation stays conservative", t do
    start_trace(t)
    {:ok, old} = Identity.current()
    Process.exit(Process.whereis(Manager), :kill)
    eventually(fn -> restarted?(old) end)
    clean(t)
    assert request("observe.start", %{"window" => true})["coverage"]["trace"] == "unknown"
  end

  defp restarted?(old) do
    with {:ok, id} <- Identity.current(),
         true <- id.runtime_id != old.runtime_id do
      Process.whereis(Manager)
    else
      _ -> false
    end
  end

  defp invoke(target) do
    :sys.replace_state(target, fn state ->
      GoodBase.TimeZone.normalize_browser("SECRET_CANARY")
      MemoryStore.keys()
      state
    end)

    assert_receive {:trace, ^target, :call, @foreign}
  end

  defp clean(t) do
    eventually(fn ->
      not Enum.any?(:trace.session_info(:all), fn {name, _} -> name == :goodbase_runtime end)
    end)

    assert {:flags, [:arity, :call]} = :trace.info(t.foreign, t.target, :flags)
    assert {:traced, :local} = :trace.info(t.foreign, @foreign, :traced)
    assert {:traced, false} = :trace.info(t.foreign, @mfa, :traced)
  end

  defp start_trace(t) do
    assert %{"state" => "active", "trace_id" => id} = request("trace.start", t.params)
    %{"trace_id" => id}
  end

  defp terminal(trace) do
    data = request("trace.status", trace)
    if data["state"] in ["stopped", "failed"], do: data
  end

  defp request(op, params) do
    assert {:ok, %{"data" => data}} = Runtime.request(op, params)
    data
  end

  defp eventually(fun, attempts \\ 200)
  defp eventually(_, 0), do: flunk("Expected lifecycle transition")

  defp eventually(fun, attempts) do
    fun.() ||
      (
        Process.sleep(10)
        eventually(fun, attempts - 1)
      )
  end
end
