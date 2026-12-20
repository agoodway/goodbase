defmodule TracePerformance.Metrics do
  @moduledoc false

  def emit(values) do
    IO.puts(:json.encode(values))
    values
  end

  def environment do
    version = Path.join([:code.root_dir(), "releases", System.otp_release(), "OTP_VERSION"])
    [_, cpu] = Regex.run(~r/model name\s+: (.+)/, File.read!("/proc/cpuinfo"))
    [_, affinity] = Regex.run(~r/Cpus_allowed_list:\s+(.+)/, File.read!("/proc/self/status"))

    emit(%{
      cpu: cpu,
      affinity: affinity,
      schedulers: System.schedulers_online(),
      otp: String.trim(File.read!(version)),
      erts: :erlang.system_info(:version) |> to_string(),
      elixir: System.version(),
      load: File.read!("/proc/loadavg") |> String.trim()
    })
  end

  def now, do: System.monotonic_time(:microsecond)

  def wait_until(deadline) do
    Process.sleep(max(0, div(deadline - now() + 999, 1000)))
  end

  def report(rounds, modes) do
    for caller <- [:target, :peer], mode <- modes do
      baseline = samples(rounds, :baseline, caller)
      current = samples(rounds, mode, caller)
      budget = max(2000, p95(baseline) / 10)
      delta = p95(Enum.zip_with(current, baseline, &-/2))
      shift = p95(current) - p95(baseline)

      emit(%{
        caller: caller,
        mode: mode,
        samples: length(current),
        median_us: rank(current, 50),
        p95_us: p95(current),
        p95_added_us: delta,
        p95_shift_us: shift,
        budget_us: budget,
        pass: delta <= budget and shift <= budget
      })
    end
  end

  defp samples(rounds, mode, caller), do: Enum.flat_map(rounds, & &1[mode][caller])
  defp p95(values), do: rank(values, 95)

  defp rank(values, percent),
    do: Enum.at(Enum.sort(values), div(length(values) * percent + 99, 100) - 1)
end
