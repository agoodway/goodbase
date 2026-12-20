# Optional backend-only comparison from app/apps/goodbase_runtime. No Mix dependencies.
# docker run --rm --pull never --network none --cpuset-cpus 12-15 \
#   -e ERL_FLAGS='+S 4:4' -e MIX_TEST_PARTITION=8474 \
#   -v "$PWD/lib/goodbase/runtime/tracing:/src:ro" -v "$PWD/test/acceptance/performance:/probe:ro" \
#   hexpm/elixir:1.19.4-erlang-27.3.4-debian-trixie-20260610-slim elixir /probe/backend_helper.exs
# Agent state changes and an acknowledging writer isolate OTP overhead. No
# recorder, byte accounting, idle manager, database or LiveView in this probe.
Code.require_file("metrics_helper.exs", __DIR__)

for file <- ~w(backend/session backend/collector backend/guard backend) do
  Code.require_file("/src/#{file}.ex")
end

ExUnit.start(assert_receive_timeout: 2000)

defmodule TracePerformance.BackendProbe do
  use ExUnit.Case

  alias GoodBase.Runtime.Tracing.Backend
  alias TracePerformance.Metrics

  @mfas [{__MODULE__, :save, 2}, {__MODULE__, :update, 2}]

  def save(state, zone), do: update(state, zone)
  def update(state, zone), do: Map.put(state, :zone, zone)

  @tag timeout: 600_000
  test "OTP backend overhead and cleanup" do
    Metrics.environment()
    target = start_supervised!({Agent, fn -> %{} end})
    peer = start_supervised!({Agent, fn -> %{} end}, id: :peer)
    pair(0, target, peer)
    flood(target)
    rounds = for i <- 1..30, do: pair(i, target, peer)
    report = Metrics.report(rounds, [:baseline, :active])
    Metrics.environment()
    assert Enum.all?(report, & &1.pass)
  end

  defp pair(i, target, peer) do
    modes = if rem(i, 2) == 0, do: [:baseline, :active], else: [:active, :baseline]

    for mode <- modes, into: %{} do
      lease = if mode == :active, do: arm(target)
      start = Metrics.now()

      {selected, other} =
        Enum.unzip(
          for slot <- 0..99 do
            Metrics.wait_until(start + slot * 50_000)
            {submit(target, slot), submit(peer, slot)}
          end
        )

      Metrics.wait_until(start + 5_000_000)
      elapsed = Metrics.now() - start

      if lease do
        Backend.stop(lease.run)
        {result, entries} = stopped(lease)
        assert result.reason == :requested and not result.unknown_loss
        assert result.accepted == 200
        assert Enum.map(entries, & &1.mfa) == List.flatten(List.duplicate(@mfas, 100))
        Metrics.emit(%{pair: i, saves_per_sec_each: 100_000_000 / elapsed})
      end

      {mode, %{target: selected, peer: other}}
    end
  end

  defp submit(pid, slot) do
    zone = if rem(slot, 2) == 0, do: "America/Chicago", else: "Etc/UTC"
    {us, :ok} = :timer.tc(fn -> Agent.update(pid, __MODULE__, :save, [zone]) end)
    assert Agent.get(pid, & &1.zone) == zone
    us
  end

  defp arm(target) do
    writer = Task.async(fn -> write([], 0) end)

    plan = %{
      target: target,
      writer: writer.pid,
      max_events: 500,
      definitions: Map.new(@mfas, &{&1, __MODULE__.module_info(:md5)}),
      deadline: System.monotonic_time() + System.convert_time_unit(10, :second, :native)
    }

    {:ok, run, monitor} = Backend.start(plan)
    assert_receive {Backend, ^run, {:escrow, session, _}}
    Backend.arm(run)
    assert_receive {Backend, ^run, {:armed, _}}
    %{run: run, monitor: monitor, session: session, writer: writer}
  end

  defp write(batches, peak) do
    receive do
      {Backend, run, {:batch, ref, entries}} ->
        Backend.ack(run, ref, :ok)
        {:memory, bytes} = Process.info(self(), :memory)
        write([entries | batches], max(peak, bytes))

      :done ->
        {batches |> Enum.reverse() |> List.flatten(), peak}
    end
  end

  defp stopped(%{run: run, monitor: monitor, session: {_, handle}, writer: writer}) do
    assert_receive {Backend, ^run, {:stopped, result}}
    assert_receive {:DOWN, ^monitor, :process, _, :normal}
    assert result.cleanup == :confirmed
    refute :trace.session_destroy(handle)
    send(writer.pid, :done)
    {entries, bytes} = Task.await(writer)
    lag = System.convert_time_unit(result.disarmed - result.cutoff, :native, :microsecond)

    Metrics.emit(%{
      reason: result.reason,
      peak_mailbox: result.peak_mailbox,
      disarm_us: lag,
      accepted: result.accepted,
      peak_writer_bytes: bytes
    })

    {result, entries}
  end

  defp flood(target) do
    lease = arm(target)
    start = Metrics.now()

    Agent.update(target, fn state ->
      Enum.reduce(1..100_000, state, fn _, acc -> save(acc, "Etc/UTC") end)
    end)

    {result, _} = stopped(lease)
    assert Agent.get(target, & &1.zone) == "Etc/UTC"
    elapsed = Metrics.now() - start
    Metrics.emit(%{flood_to_clean_us: elapsed})
    assert elapsed <= 500_000
    assert result.reason in [:rate_limit, :mailbox_pressure, :sink_backpressure, :event_limit]
    assert result.accepted <= 500
  end
end
