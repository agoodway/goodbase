# Explicit file only. From app/apps/goodbase_runtime on a disposable Linux runner:
# MIX_TEST_PARTITION=8474 ERL_FLAGS='+S 4:4' taskset -c 4-7 mix test test/acceptance/performance/tracing_helper.exs
# Pick four available CPUs and an unused test DB suffix. Allow about eight minutes.
# Round zero warms the fixture. JSON records use microseconds and bytes.
# Save latency spans the connected form event through the rendered reply.
# SQL verification, setup, draining and readback are outside the timer.
# Each arm gets a fresh Development generation without a listener. Connected views
# share a fresh SQL sandbox per round. Offset peers by half a period to avoid synchronized DB waits.
Code.require_file("metrics_helper.exs", __DIR__)

defmodule TracePerformance.Live do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  alias Ecto.Adapters.SQL.Sandbox
  alias GoodBase.{Accounts, Repo, Runtime, TimeZone}
  alias GoodBase.Runtime.{Development, Generation, Identity, ProcessRefs, SettingsSave, Tracing}
  alias GoodBase.Runtime.Tracing.Manager
  alias GoodBaseWeb.TestHelpers
  alias TracePerformance.Metrics

  @mfas ~w(GoodBaseWeb.AccountSettingsLive.handle_event/3 GoodBase.Accounts.update_account_settings/2)
  @modes [:baseline, :idle, :active]
  @app Path.expand("../../../../..", __DIR__)

  setup do
    assert System.get_env("MIX_TEST_PARTITION") not in [nil, ""]
    assert System.schedulers_online() == 4
    previous = Application.fetch_env(:goodbase_runtime, Tracing)

    on_exit(fn ->
      case previous do
        {:ok, opts} -> Application.put_env(:goodbase_runtime, Tracing, opts)
        :error -> Application.delete_env(:goodbase_runtime, Tracing)
      end
    end)

    :ok
  end

  @tag timeout: 900_000
  test "P4 connected settings throughput, overhead and pressure" do
    Metrics.environment()
    _warmup = trial(0)
    flood = with_views(1, fn [view] -> flood(view.view.pid) end)
    rounds = for i <- 1..30, do: trial(i)
    report = Metrics.report(rounds, @modes)
    Metrics.environment()

    failures = %{
      latency: Enum.reject(report, & &1.pass),
      capture: Enum.count(rounds, &(not &1.active.complete)),
      overrun: Enum.count(rounds, fn r -> Enum.any?(@modes, &(r[&1].overrun_us > 0)) end),
      flood: not flood.pass
    }

    assert failures == %{latency: [], capture: 0, overrun: 0, flood: false}
  end

  defp trial(i) do
    with_views(2, fn [target, peer] ->
      assert target.view.pid != peer.view.pid
      round(i, target, peer)
    end)
  end

  defp with_views(count, run) do
    :ok = Sandbox.checkout(Repo)
    :ok = Sandbox.mode(Repo, {:shared, self()})
    context = TestHelpers.register_and_log_in_user(%{conn: Phoenix.ConnTest.build_conn()})
    fixtures = for _ <- 1..count, do: SettingsSave.connect(context)

    try do
      run.(fixtures)
    after
      for %{view: %{proxy: {_, _, pid}}} <- fixtures, do: GenServer.stop(pid)
      :ok = Sandbox.checkin(Repo)
    end
  end

  defp round(i, target, peer) do
    {left, right} = Enum.split(@modes, rem(i, 3))

    for mode <- right ++ left, into: %{} do
      observation = start_generation(mode)
      trace = if mode == :active, do: arm(observation, target.view.pid, @mfas)
      result = workload(target, peer, trace)

      if mode == :idle do
        window = request("observe.get", Map.take(observation, ["observation_id"]))
        assert window["coverage"]["trace"] == "clear"
      end

      stop_supervised!(Generation)
      result |> Map.drop([:target, :peer]) |> Map.merge(%{round: i, mode: mode}) |> Metrics.emit()
      {mode, result}
    end
  end

  defp start_generation(mode) do
    Application.put_env(:goodbase_runtime, Tracing,
      enabled: mode != :baseline,
      applications: [:goodbase, :goodbase_web]
    )

    [{Generation, opts}] = Development.children()

    opts =
      opts |> Keyword.delete(:listener) |> Keyword.put(:identity, [{Identity, app_dir: @app}])

    start_supervised!({Generation, opts})
    assert is_pid(Process.whereis(Manager)) == (mode != :baseline)
    clean!()
    request("observe.start", %{"window" => true, "ttl_ms" => 20_000})
  end

  defp arm(observation, pid, mfas) do
    {:ok, id} = ProcessRefs.identify(pid)

    params = %{
      "observation_id" => observation["observation_id"],
      "process_id" => id,
      "mfas" => mfas,
      "max_events" => 500,
      "duration_ms" => 10_000,
      "request_id" => "perf"
    }

    assert %{"state" => "active", "max_events" => 500} = data = request("trace.start", params)
    [session] = sessions(pid)
    {:tracer, collector} = :trace.info(session, pid, :tracer)
    {Map.take(data, ["trace_id"]), collector}
  end

  defp workload(target, peer, trace) do
    sampler = Task.async(fn -> sample(trace, %{vm_bytes: 0, collector_bytes: 0}) end)
    start = Metrics.now()
    other = Task.async(fn -> saves(peer, start + 25_000) end)
    selected = saves(target, start)
    unselected = Task.await(other)
    overrun = max(0, Metrics.now() - start - 5_000_000)
    Metrics.wait_until(start + 5_000_000)
    elapsed = Metrics.now() - start
    send(sampler.pid, :done)
    peaks = Task.await(sampler)
    stats = if trace, do: capture(trace), else: %{idle_sessions: length(sessions(:all))}
    clean!()

    Map.merge(peaks, stats)
    |> Map.merge(%{
      target: selected,
      peer: unselected,
      overrun_us: overrun,
      saves_per_sec_each: 100_000_000 / elapsed
    })
  end

  # Observed 50 ms samples, not allocator high-water marks. The backend
  # additionally samples the collector mailbox on the trace path.
  defp sample(trace, peaks) do
    if is_nil(trace), do: clean!()
    bytes = if trace, do: memory(elem(trace, 1)), else: 0

    peaks = %{
      vm_bytes: max(peaks.vm_bytes, :erlang.memory(:total)),
      collector_bytes: max(peaks.collector_bytes, bytes)
    }

    receive do
      :done -> peaks
    after
      50 -> sample(trace, peaks)
    end
  end

  defp memory(pid) do
    case Process.info(pid, :memory) do
      {:memory, bytes} -> bytes
      nil -> 0
    end
  end

  defp saves(fixture, start) do
    for slot <- 0..99 do
      zone = if rem(slot, 2) == 0, do: "America/Chicago", else: "Etc/UTC"
      params = %{"account" => %{"time_zone" => zone}}
      Metrics.wait_until(start + slot * 50_000)
      {us, html} = :timer.tc(fn -> render_submit(fixture.view, "save", params) end)
      assert html =~ "Account settings saved."
      assert Accounts.get_account(fixture.account.id).time_zone == zone
      us
    end
  end

  defp capture({id, _}) do
    stopped = request("trace.stop", id)
    data = if stopped["state"] == "stopping", do: terminal(id, Metrics.now()), else: stopped
    stats = stats(data)

    complete =
      data["coverage"] == "complete_in_scope" and data["reason"] == "requested" and
        data["counts"]["unknown_loss"] == false and data["counts"]["known_dropped"] == 0 and
        stats.accepted == 200 and
        Enum.sort(Map.values(data["counts"]["by_definition"])) == [100, 100]

    if complete do
      events = read_all(id, nil, 200)
      assert Enum.map(events, & &1["trace_seq"]) == Enum.to_list(1..200)
    end

    Map.put(stats, :complete, complete)
  end

  defp read_all(id, cursor, remaining) when remaining > 0 do
    page = request("trace.read", Map.merge(id, %{"limit" => 100, "cursor" => cursor}))
    events = page["events"]
    assert events != []

    case page["next_cursor"] do
      nil -> events
      next -> events ++ read_all(id, next, remaining - length(events))
    end
  end

  defp stats(%{"counts" => %{"accepted" => nil}} = data) do
    assert data["cleanup"] == "confirmed"

    %{
      accepted: nil,
      committed: data["counts"]["committed"],
      reason: data["reason"],
      disarm_us: nil
    }
  end

  defp stats(data) do
    assert data["cleanup"] == "confirmed"
    accepted = data["counts"]["accepted"]
    committed = data["counts"]["committed"]
    cap = data["effective_max_events"]

    assert committed in 0..accepted and accepted in 0..cap and cap in 1..500,
           inspect(data["counts"])

    assert data["event_bytes"] in 1..1024 and data["max_bytes"] in 1..262_144
    assert accepted * data["event_bytes"] <= data["max_bytes"]

    %{
      accepted: accepted,
      committed: committed,
      effective_cap: cap,
      reason: data["reason"],
      peak_mailbox: data["peak_mailbox"],
      reserved_bytes: accepted * data["event_bytes"],
      disarm_us: data["disarmed_mono_us"] - data["cutoff_mono_us"],
      admitted_per_sec:
        accepted * 1_000_000 / max(1, data["cutoff_mono_us"] - data["armed_mono_us"])
    }
  end

  defp flood(pid) do
    observation = start_generation(:active)
    {id, collector} = arm(observation, pid, ["GoodBase.TimeZone.normalize_browser/1"])
    bytes = memory(collector)
    start = Metrics.now()

    :sys.replace_state(pid, fn state ->
      Enum.each(1..100_000, fn _ -> TimeZone.normalize_browser("UTC") end)
      state
    end)

    data = terminal(id, start)
    clean!()
    elapsed = Metrics.now() - start
    assert Process.alive?(pid)
    stop_supervised!(Generation)
    stats = stats(data)

    pass =
      stats.reason in ~w(event_limit rate_limit byte_limit sink_backpressure mailbox_pressure) and
        is_integer(stats.disarm_us) and stats.disarm_us in 0..500_000 and elapsed <= 500_000

    Metrics.emit(
      Map.merge(stats, %{pass: pass, flood_to_clean_us: elapsed, initial_collector_bytes: bytes})
    )
  end

  defp terminal(id, start) do
    data = request("trace.status", id)

    if data["state"] in ["stopped", "failed"] do
      data
    else
      assert Metrics.now() - start < 1_000_000
      Process.sleep(1)
      terminal(id, start)
    end
  end

  defp clean!, do: assert(sessions(:all) == [])

  defp sessions(pid),
    do: Enum.filter(:trace.session_info(pid), &(elem(&1, 0) == :goodbase_runtime))

  defp request(op, params) do
    assert {:ok, %{"data" => data}} = Runtime.request(op, params)
    data
  end
end
